#!/bin/sh
umask 077
action=${1:-}
path=${2:-}
case "$action" in
    diagnose|manager-check|dat-check|enable|disable|restart|update-geo|uninstall|core-check|core-update|reset-settings|manager-update|switch-link|select-link) ;;
    sub-vless|sub-json|sub-json-use|sub-json-rename|sub-json-delete|sub-list|sub-apply|sub-import|sub-refresh|sub-forget|sub-manual|sub-use|set-dns|set-health-settings|set-exclusions|set-routes|import-backup|add-link|set-link|delete-link) ;;
    *) rmdir /tmp/xray-smart-web-job.lock 2>/dev/null; exit 2 ;;
esac
finish_job(){
    code=$?
    if [ "$code" != 0 ];then
        reason=$(head -c 1024 /tmp/xray-smart-job-status 2>/dev/null)
        printf '%s %s (код %s) %s\n' "$(date -Iseconds)" "$action" "$code" "$reason" >> /tmp/xray-smart-manager.log
    fi
    rm -f /tmp/xray-smart-web-payload /tmp/xray-smart-web-job.lock/owner.$$; rmdir /tmp/xray-smart-web-job.lock 2>/dev/null || true
}
trap finish_job EXIT
trap 'exit 1' HUP INT TERM
touch /tmp/xray-smart-web-job.lock/owner.$$ || exit 1
printf 'Выполняется: %s\n' "$action" > /tmp/xray-smart-job-status
case "$action" in
    diagnose)
        rm -f /tmp/xray-smart-diagnostic.txt /tmp/xray-smart-diagnostic.meta
        message=$(/usr/libexec/xray-smart/actions.sh "$action"); result=$?
        if [ "$result" = 0 ]; then
            printf 'Готово: %s\n' "$message" > /tmp/xray-smart-job-status
        else echo 'Ошибка: не удалось завершить диагностику.' > /tmp/xray-smart-job-status; fi
        exit "$result" ;;
    sub-vless|sub-json|sub-json-use|sub-json-rename|sub-json-delete|sub-list|sub-apply|sub-import|sub-refresh|sub-forget|sub-manual|sub-use)
        sh /usr/libexec/xray-smart/subscription.sh "$action" >/dev/null 2>&1; result=$?
        if [ "$result" = 0 ]; then prefix=Готово; else prefix=Ошибка; fi
        printf '%s: %s\n' "$prefix" "$(cat /tmp/xray-smart-sub-status 2>/dev/null || echo 'Проверь подписку.')" > /tmp/xray-smart-job-status
        exit "$result" ;;
    manager-update)
        rm -f /tmp/xray-smart-github.json
        sh /usr/libexec/xray-smart/github-update.sh install "$(cat /tmp/xray-smart-web-payload)"; result=$?
        if [ "$result" = 0 ]; then
            echo 'Готово: manager-update'
        else
            reason=$(jq -r '.message // empty' /tmp/xray-smart-github.json 2>/dev/null)
            echo "Ошибка: ${reason:-проверь журнал обновления.}"
        fi > /tmp/xray-smart-job-status
        exit "$result" ;;
    core-check|core-update)
        rm -f /etc/xray-smart/core-update-message
        /usr/libexec/xray-smart/actions.sh "$action"; result=$?
        if [ "$result" != 0 ];then
            reason=$(cat /etc/xray-smart/core-update-message 2>/dev/null)
            printf 'Ошибка: %s\n' "${reason:-Скачай данные для диагностики.}" > /tmp/xray-smart-job-status
            exit "$result"
        fi ;;
    dat-check|update-geo)
        rm -f /tmp/xray-smart-geo-message
        /usr/libexec/xray-smart/actions.sh "$action"; result=$?
        if [ "$result" != 0 ] && [ -s /tmp/xray-smart-geo-message ]; then
            printf 'Ошибка: %s\n' "$(cat /tmp/xray-smart-geo-message)" > /tmp/xray-smart-job-status
            exit "$result"
        fi ;;
    switch-link|select-link)
        message=$(/usr/libexec/xray-smart/actions.sh "$action" "$path"); result=$?
        echo "$message"
        if [ "$result" = 0 ]; then prefix=Готово; else prefix=Ошибка; fi
        printf '%s: %s\n' "$prefix" "${message:-Скачай данные для диагностики.}" > /tmp/xray-smart-job-status
        exit "$result" ;;
    set-link) /usr/libexec/xray-smart/actions.sh set-link "$2" /tmp/xray-smart-web-payload; result=$? ;;
    delete-link)
        message=$(/usr/libexec/xray-smart/actions.sh delete-link "$2");result=$?
        printf '%s\n' "${message:-Удаление не завершено. Проверь список ключей.}"
        if [ "$result" != 0 ];then
            printf 'Ошибка: %s\n' "${message:-Обнови список ключей и повтори удаление.}" > /tmp/xray-smart-job-status
            exit "$result"
        fi ;;
    set-dns)
        message=$(/usr/libexec/xray-smart/actions.sh set-dns /tmp/xray-smart-web-payload);result=$?
        if [ "$result" = 0 ];then prefix=Готово;else prefix=Ошибка;fi
        printf '%s: %s\n' "$prefix" "${message:-Проверь настройки DNS.}" > /tmp/xray-smart-job-status
        exit "$result" ;;
    set-exclusions)
        message=$(/usr/libexec/xray-smart/actions.sh "$action" /tmp/xray-smart-web-payload);result=$?
        if [ "$result" = 0 ];then printf 'Готово: %s\n' "$message";else echo 'Ошибка: исключения не применены. Проверь адрес и данные для диагностики.';fi > /tmp/xray-smart-job-status
        exit "$result" ;;
    set-health-settings|set-routes|import-backup|add-link) /usr/libexec/xray-smart/actions.sh "$action" /tmp/xray-smart-web-payload; result=$? ;;
    *) /usr/libexec/xray-smart/actions.sh "$action"; result=$? ;;
esac
rm -f /tmp/xray-smart-web-payload
if [ "$result" -eq 0 ]; then
    printf 'Готово: %s\n' "$action" > /tmp/xray-smart-job-status
else
    printf 'Ошибка: %s. Скачай данные для диагностики.\n' "$action" > /tmp/xray-smart-job-status
fi
exit "$result"
