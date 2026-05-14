#!/bin/bash
# ВКО Simulation — RLS Engine
# Generic radar station logic. Source after setting:
#   RLS_NAME, RLS_X, RLS_Y, RLS_RANGE, RLS_AZIMUTH, RLS_ANGLE, RLS_TYPE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$PROJECT_DIR/config.sh"
source "$PROJECT_DIR/lib.sh"

check_environment "$RLS_NAME"
acquire_lock "$RLS_NAME" || exit 1

cleanup() {
    echo "[$RLS_NAME] Завершение работы..."
    release_lock "$RLS_NAME"
    exit 0
}
trap cleanup SIGINT SIGTERM

declare -A first_x
declare -A first_y
declare -A first_ts
declare -A detected_sent
declare -A closed
declare -A last_seen
declare -A spro_reported  # Добавляем объявление массива для отслеживания сообщений о движении к СПРО

echo "[$RLS_NAME] РЛС типа $RLS_TYPE запущена. Координаты: ($RLS_X, $RLS_Y)"
echo "[$RLS_NAME] Азимут: ${RLS_AZIMUTH}°, Угол обзора: ${RLS_ANGLE}°, Дальность: $((RLS_RANGE/1000)) км"
log_to_file "$LOGS_DIR/${RLS_NAME,,}.log" "[$RLS_NAME] Запуск. Тип: $RLS_TYPE, X=$RLS_X Y=$RLS_Y, Азимут=$RLS_AZIMUTH°, Угол=$RLS_ANGLE°"

# ─── KP commands ─────────────────────────────────────────────────────────
process_kp_commands() {
    local cmd
    cmd=$(read_kp_command "$RLS_NAME" 2>/dev/null)
    [[ -z "$cmd" ]] && return

    IFS='|' read -r ts sender cmd_type payload <<< "$cmd"

    case "$cmd_type" in
        ping)
            send_to_kp "$RLS_NAME" "pong" "" "0" "0" "работоспособна"
            ;;
    esac
}

# ─── Cleanup stale state ─────────────────────────────────────────────────
cleanup_stale() {
    local now target_id
    now=$(date +%s)
    for target_id in "${!last_seen[@]}"; do
        if (( now - ${last_seen[$target_id]} > 12 )); then
            unset "last_seen[$target_id]"
            unset "first_x[$target_id]"
            unset "first_y[$target_id]"
            unset "first_ts[$target_id]"
            unset "detected_sent[$target_id]"
            unset "closed[$target_id]"
            unset "spro_reported[$target_id]"  # Очищаем флаг сообщения о СПРО
        fi
    done
}

# ─── Main loop ────────────────────────────────────────────────────────────
echo "[$RLS_NAME] Начало сканирования целей..."
while true; do
    process_kp_commands
    while read -r target_id tx ty; do
        [[ -n "$target_id" ]] || continue
        last_seen[$target_id]=$(date +%s)

        [[ "${closed[$target_id]:-0}" -eq 1 ]] && continue

        # Zone check
        if ! in_rls_sector "$tx" "$ty" "$RLS_X" "$RLS_Y" "$RLS_RANGE" "$RLS_AZIMUTH" "$RLS_ANGLE"; then
            continue
        fi

        # Store first sighting
        if [[ -z "${first_x[$target_id]:-}" ]]; then
            first_x[$target_id]="$tx"
            first_y[$target_id]="$ty"
            first_ts[$target_id]=$(epoch_ms)
            continue
        fi

        # Second sighting — speed = distance / elapsed time
        now_ms=$(epoch_ms)
        dt=$(( now_ms - ${first_ts[$target_id]} ))
        if (( dt <= 0 )); then
            dt=$(awk -v s="$SLEEP_TIME" 'BEGIN {printf "%.0f", s * 1000}')
        fi
        dist=$(calc_distance "${first_x[$target_id]}" "${first_y[$target_id]}" "$tx" "$ty")
        speed_ms=$(awk -v d="$dist" -v t="$dt" 'BEGIN {printf "%.0f\n", d / (t / 1000.0)}')
        if [[ "$speed_ms" == "0" ]]; then
            continue
        fi

        # Определяем тип цели по последнему символу ID
        target_type_by_id=""
        last_char="${target_id: -1:1}"
        case "$last_char" in
            b) target_type_by_id="Бал.блок" ;;
            s) target_type_by_id="Самолет" ;;
            r) target_type_by_id="К.ракета" ;;
            *) target_type_by_id="Неизвестно" ;;
        esac

        # Фильтрация: отправляем только баллистические блоки (ID оканчивается на 'b')
        if [[ "$target_type_by_id" != "Бал.блок" ]]; then
            continue  # Пропускаем все цели, кроме баллистических блоков
        fi

        # Первая засечка — логируем только один раз
        if [[ "${detected_sent[$target_id]:-0}" -eq 0 ]]; then
            log_to_file "$LOGS_DIR/${RLS_NAME,,}.log" \
                "[$RLS_NAME] обнаружена баллистическая цель ID:$target_id с координатами $tx $ty"
            send_to_kp "$RLS_NAME" "detected" "$target_id" "$tx" "$ty" "первая засечка баллистической цели"
            detected_sent[$target_id]=1
        fi

        # Вторая засечка
        log_to_file "$LOGS_DIR/${RLS_NAME,,}.log" \
            "[$RLS_NAME] 2-я засечка баллистической цели ID:$target_id ($tx, $ty)"
        send_to_kp "$RLS_NAME" "detected" "$target_id" "$tx" "$ty" \
            "2-я засечка, тип $target_type_by_id"

        # Проверка направления к СПРО — только если ещё не отправляли
        bearing_to_spro=$(calc_bearing "$tx" "$ty" "$SPRO_CENTER_X" "$SPRO_CENTER_Y")
        bearing_of_target=$(calc_bearing "${first_x[$target_id]}" "${first_y[$target_id]}" "$tx" "$ty")

        # Безопасный расчёт разницы азимутов с проверкой ошибок
        if [[ -n "$bearing_to_spro" && -n "$bearing_of_target" ]]; then
            diff=$(awk -v a="$bearing_of_target" -v b="$bearing_to_spro" '
            BEGIN {
                d = a - b
                if (d < 0) d = -d
                if (d > 180) d = 360 - d
                printf "%.0f\n", d
            }')
            # Проверяем, что diff — число
            if [[ "$diff" =~ ^[0-9]+$ ]] && (( diff <= 45 )); then
                if [[ "${spro_reported[$target_id]:-0}" -eq 0 ]]; then
                    log_to_file "$LOGS_DIR/${RLS_NAME,,}.log" \
                        "[$RLS_NAME] баллистическая цель ID:$target_id движется к СПРО (отклонение ${diff}°)"
                    send_to_kp "$RLS_NAME" "direction_spro" "$target_id" "$tx" "$ty" \
                        "БР движется к СПРО, отклонение ${diff}°"
                    spro_reported[$target_id]=1
                fi
            fi
        else
            echo "[$RLS_NAME] Ошибка: не удалось рассчитать азимут для цели $target_id" >&2
        fi

        closed[$target_id]=1


    done < <(list_latest_targets)

    cleanup_stale
    sleep "$SLEEP_TIME"
done

cleanup
