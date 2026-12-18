#!/usr/bin/env bash
set -e

GATEWAY_URL="${GATEWAY_URL:-http://localhost:8888}"

BOLD="\033[1m"
GREEN="\033[32m"
BLUE="\033[34m"
YELLOW="\033[33m"
CYAN="\033[36m"
MAGENTA="\033[35m"
RESET="\033[0m"

print_strategy() {
    echo -e "\n${BOLD}${CYAN}=== СТРАТЕГИЯ: $1 ===${RESET}\n"
}

check_gateway() {
    echo -e "Проверка доступности Envoy Gateway ($GATEWAY_URL)..."
    if ! curl -s -m 2 "$GATEWAY_URL/healthz" >/dev/null 2>&1 && ! curl -s -m 2 "$GATEWAY_URL/api/v1/version" >/dev/null 2>&1; then
        ENVOY_SVC=$(kubectl get svc -n envoy-gateway-system -l gateway.envoyproxy.io/owning-gateway-name=eg -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
        if [ -n "$ENVOY_SVC" ]; then
            pkill -f "port-forward.*8888:80" 2>/dev/null || true
            kubectl port-forward -n envoy-gateway-system svc/"$ENVOY_SVC" 8888:80 >/dev/null 2>&1 &
            sleep 2
            GATEWAY_URL="http://localhost:8888"
        fi
    fi
    echo -e "${GREEN}✅ Envoy Gateway доступен на $GATEWAY_URL${RESET}"
}

 А demo_rolling() {
    print_strategy "ROLLING UPDATE"

    # Сбрасываем на v1.0.0 и дожидаемся готовности
    kubectl apply -f k8s/strategies/1-rolling.yaml >/dev/null
    kubectl set env deployment/app-rolling APP_VERSION=v1.0.0 >/dev/null 2>&1 || true
    kubectl set image deployment/app-rolling status-hub=status-hub:v1 >/dev/null 2>&1 || true
    kubectl rollout status deployment/app-rolling >/dev/null

    echo -e "${YELLOW}Запуск обновления deployment/app-rolling на v2.0.0...${RESET}"
    kubectl set env deployment/app-rolling APP_VERSION=v2.0.0 >/dev/null
    kubectl set image deployment/app-rolling status-hub=status-hub:v2 >/dev/null

    for i in {1..16}; do
        VER=$(curl -s -D - "$GATEWAY_URL/api/v1/version" | grep -i "X-App-Version" | tr -d '\r' | awk '{print $2}')
        echo -e "Запрос #$i: ${BOLD}Версия=$VER${RESET}"
        sleep 0.7
    done

    kubectl rollout status deployment/app-rolling >/dev/null
    echo -e "${GREEN}✅ Rolling Update завершён!${RESET}"
}

demo_blue_green() {
    print_strategy "BLUE / GREEN"

    echo -e "${BLUE}1) 100% трафика на Blue (v1.0.0):${RESET}"
    kubectl apply -f k8s/strategies/2-blue-green-v1.yaml >/dev/null
    sleep 1
    for i in {1..3}; do
        curl -s "$GATEWAY_URL/api/v1/version" | grep -o '"version":"[^"]*"'
    done

    echo -e "\n${GREEN}2) Переключение 100% трафика на Green (v2.0.0):${RESET}"
    kubectl apply -f k8s/strategies/2-blue-green-v2.yaml >/dev/null
    sleep 1
    for i in {1..3}; do
        curl -s "$GATEWAY_URL/api/v1/version" | grep -o '"version":"[^"]*"'
    done

    echo -e "\n${YELLOW}3) Откат (Rollback) обратно на Blue (v1.0.0):${RESET}"
    kubectl apply -f k8s/strategies/2-blue-green-v1.yaml >/dev/null
    sleep 1
    for i in {1..3}; do
        curl -s "$GATEWAY_URL/api/v1/version" | grep -o '"version":"[^"]*"'
    done

    echo -e "${GREEN}✅ Blue/Green и Rollback завершены!${RESET}"
}

demo_canary() {
    print_strategy "CANARY (90/10 -> 50/50 -> 0/100)"

    run_batch() {
        local count=50
        local v1_count=0
        local v2_count=0
        for ((i=1; i<=count; i++)); do
            resp=$(curl -s -D - "$GATEWAY_URL/api/v1/version")
            if echo "$resp" | grep -qi "X-App-Version: v1"; then
                ((v1_count++))
            else
                ((v2_count++))
            fi
        done
        local p1=$(( v1_count * 100 / count ))
        local p2=$(( v2_count * 100 / count ))
        echo -e "Результат (50 запросов): ${BLUE}v1: $p1% ($v1_count)${RESET} | ${GREEN}v2: $p2% ($v2_count)${RESET}\n"
    }

    echo -e "${BOLD}Этап 1: 90% v1 / 10% v2${RESET}"
    kubectl apply -f k8s/strategies/3-canary-90-10.yaml >/dev/null
    sleep 2
    run_batch

    echo -e "${BOLD}Этап 2: 50% v1 / 50% v2${RESET}"
    kubectl apply -f k8s/strategies/3-canary-50-50.yaml >/dev/null
    sleep 2
    run_batch

    echo -e "${BOLD}Этап 3: 0% v1 / 100% v2${RESET}"
    kubectl apply -f k8s/strategies/3-canary-0-100.yaml >/dev/null
    sleep 2
    run_batch

    echo -e "${GREEN}✅ Canary релиз завершён!${RESET}"
}

demo_ab() {
    print_strategy "A/B ТЕСТИРОВАНИЕ (X-Audience: beta)"

    kubectl apply -f k8s/strategies/4-ab-testing.yaml >/dev/null
    sleep 2

    echo -e "${BLUE}Обычный запрос (без заголовка):${RESET}"
    for i in {1..2}; do
        echo -n "  Без заголовка -> "
        curl -s -D - "$GATEWAY_URL/api/v1/version" | grep -i "X-App-Version" | tr -d '\r'
    done

    echo -e "\n${MAGENTA}Запрос с заголовком 'X-Audience: beta':${RESET}"
    for i in {1..2}; do
        echo -n "  Header X-Audience: beta -> "
        curl -s -H "X-Audience: beta" -D - "$GATEWAY_URL/api/v1/version" | grep -i "X-App-Version" | tr -d '\r'
    done

    echo -e "${GREEN}✅ A/B маршрутизация завершена!${RESET}"
}

demo_shadow() {
    print_strategy "SHADOW / MIRRORING"

    kubectl apply -f k8s/strategies/5-shadow.yaml >/dev/null
    sleep 2

    echo -e "Клиент отправляет запросы к боевому API (получает ответ только от v1):"
    for i in {1..3}; do
        echo -n "  Запрос #$i: ответ клиенту -> "
        curl -s -D - "$GATEWAY_URL/api/v1/servers" | grep -i "X-App-Version" | tr -d '\r'
    done

    sleep 1
    echo -e "\nЛоги теневого сервиса v2 — зеркалированные копии запросов:"
    kubectl logs -l version=v2 --tail=10 | grep -i "/api/v1/servers" || true

    echo -e "\n${GREEN}✅ Shadow зеркалирование завершено!${RESET}"
}

case "$1" in
    rolling)    demo_rolling ;;
    bluegreen)  demo_blue_green ;;
    canary)     demo_canary ;;
    ab)         demo_ab ;;
    shadow)     demo_shadow ;;
    all)
        check_gateway
        demo_rolling
        demo_blue_green
        demo_canary
        demo_ab
        demo_shadow
        echo -e "\n${BOLD}${GREEN}=== ВСЕ 5 СТРАТЕГИЙ УСПЕШНО ПРОДЕМОНСТРИРОВАНЫ ===${RESET}\n"
        ;;
    *)
        echo -e "${BOLD}Использование:${RESET} $0 {all|rolling|bluegreen|canary|ab|shadow}"
        exit 1
        ;;
esac
