#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
set -euo pipefail

config=/etc/sysctl.d/90-spaceguard-vps.conf
state=/var/backups/spaceguard-vps
mode=${1:---help}
if (($#)); then shift; fi
interface=
new_port=
enable_ufw=0
profile=
panel_source=
monitor_source=
ports=()
vpn_ports=(80/tcp 443/tcp 443/udp 4443/tcp)
panel_ports=(62050 62051)
monitor_port=9100
die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'EOF'
spaceguard-vps.sh plan|apply [--rps INTERFACE]
spaceguard-vps.sh rollback
spaceguard-vps.sh packages
spaceguard-vps.sh check
spaceguard-vps.sh secure --ssh-port PORT [--allow PORT/tcp|PORT/udp] [--enable-ufw]
spaceguard-vps.sh secure --profile spaceguard-vpn --ssh-port PORT --panel-source IP [--monitor-source IP] [--enable-ufw]
spaceguard-vps.sh confirm-firewall
spaceguard-vps.sh finish-ssh
spaceguard-vps.sh admin-add USER PUBLIC_KEY_FILE
spaceguard-vps.sh admin-lock
spaceguard-vps.sh admin-unlock

plan          Показать план и CPU-флаги без изменений.
apply         Применить настройки ядра и сохранить резервную копию.
rollback      Восстановить состояние до последнего apply.
check         Показать системные настройки, SSH, UFW и Fail2ban.
packages      Установить UFW, Fail2ban и системные утилиты из APT.
secure        Открыть новый SSH-порт рядом со старым и подготовить правила UFW.
confirm-firewall  Подтвердить включение UFW из новой SSH-сессии.
finish-ssh    Закрыть старый SSH-listener после входа на новый порт.
admin-add     Создать администратора с ключом и доступом к sudo.
admin-lock    Отключить root и парольный SSH после входа этим администратором.
admin-unlock  Снять ограничения, установленные командой admin-lock.
--rps IFACE   Выбрать интерфейс для RPS/RFS вместо интерфейса маршрута по умолчанию.
EOF
}

case "$mode" in
    -h|--help) usage; exit 0 ;;
    plan|apply|rollback|packages|check|secure|finish-ssh|confirm-firewall|rps-boot|admin-add|admin-lock|admin-unlock) ;;
    *) die "ожидается plan, apply или rollback" ;;
esac
if [[ "$mode" == admin-add ]]; then
    (($# == 2)) && [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,30}$ && "$1" != root ]] ||
        die "ожидаются имя нового администратора и файл публичного ключа"
    admin_user=$1
    admin_key_file=$2
    shift 2
fi
while (($#)); do
    [[ "$mode" == plan || "$mode" == apply || "$mode" == secure || "$mode" == rps-boot ]] || die "$mode не принимает параметры"
    case "$1" in
        --udp-buffers) [[ "$mode" != secure ]] || die "параметр доступен в plan/apply"; : ;;
        --limits) [[ "$mode" == plan || "$mode" == apply ]] || die "параметр доступен в plan/apply"; : ;;
        --ssh-port)
            [[ "$mode" == secure && ${2:-} =~ ^[1-9][0-9]{0,4}$ ]] && (( $2 <= 65535 )) ||
                die "укажите номер нового SSH-порта"
            new_port=$2
            shift ;;
        --allow)
            [[ "$mode" == secure && ${2:-} =~ ^([1-9][0-9]{0,4})/(tcp|udp)$ ]] &&
                (( BASH_REMATCH[1] <= 65535 )) || die "ожидается PORT/tcp или PORT/udp"
            ports+=("$2")
            shift ;;
        --profile|--panel-source|--monitor-source)
            [[ "$mode" == secure && -n ${2:-} ]] || die "укажите значение для $1 в secure"
            case "$1" in
                --profile) [[ "$2" == spaceguard-vpn ]] || die "неизвестный профиль: $2"; profile=$2 ;;
                --panel-source) panel_source=$2 ;;
                --monitor-source) monitor_source=$2 ;;
            esac
            shift ;;
        --enable-ufw) [[ "$mode" == secure ]] || die "параметр доступен в secure"; enable_ufw=1 ;;
        --rps)
            [[ "$mode" != secure ]] || die "параметр недоступен в secure"
            [[ ${2:-} =~ ^[[:alnum:]_][[:alnum:]_.-]{0,14}$ ]] || die "укажите сетевой интерфейс"
            interface=$2
            shift ;;
        *) die "неизвестный параметр: $1" ;;
    esac
    shift
done

validate_source() {
    [[ "$1" =~ ^([[:xdigit:]:]+|[0-9.]+)(/[1-9][0-9]{0,2})?$ ]] &&
        [[ "$1" == *.* || "$1" == *:* ]] || die "ожидается IP-адрес или конкретная подсеть"
}

if [[ "$profile" == spaceguard-vpn ]]; then
    [[ -n "$panel_source" ]] || die "для spaceguard-vpn нужен --panel-source"
    monitor_source=${monitor_source:-$panel_source}
    validate_source "$panel_source"
    validate_source "$monitor_source"
    for rule in "${ports[@]}"; do
        case "$rule" in
            62050/tcp|62051/tcp|9100/tcp) die "порт $rule требует правила с адресом источника" ;;
        esac
    done
    case "$new_port" in
        80|443|4443|9100|10085|10443|10444|10445|62050|62051)
            die "SSH-порт $new_port зарезервирован профилем SpaceGuard" ;;
    esac
    ports=("${vpn_ports[@]}" "${ports[@]}")
elif [[ -n "$panel_source" || -n "$monitor_source" ]]; then
    die "адреса панели и мониторинга задаются с --profile spaceguard-vpn"
fi

[[ $(uname -s) == Linux ]] || die "требуется Linux"
if [[ "$mode" != plan && "$mode" != check ]]; then
    ((EUID == 0)) || die "требуются права root"
    umask 077
    install -d -m 700 "$state"
    exec 9>"$state/lock"
    flock -n 9 || die "уже выполняется другая операция"
fi

ssh_dropin=/etc/ssh/sshd_config.d/00-spaceguard-vps-port.conf
ssh_state=$state/ssh-ports
admin_state=$state/ssh-admin
admin_dropin=/etc/ssh/sshd_config.d/00-spaceguard-vps-access.conf
merge_reserved_ports() {
    awk -F, '{for (i=1; i<=NF; i++) if ($i ~ /^[0-9]+(-[0-9]+)?$/ && !seen[$i]++) {
        printf "%s%s", sep, $i; sep=","
    }}'
}
firewall_timer=spaceguard-vps-ufw-revert
ssh_local_port() {
    local client_ip client_port server_ip server_port
    read -r client_ip client_port server_ip server_port <<< "${SSH_CONNECTION:-}"
    [[ "$client_ip" =~ ^[0-9A-Fa-f:.]+$ && "$server_port" =~ ^[1-9][0-9]{0,4}$ ]] ||
        die "выполните команду из SSH-сессии, передав SSH_CONNECTION через sudo"
    current_port=$server_port
    admin_source=$client_ip
}

ssh_reload() {
    if systemctl is-active --quiet ssh.socket; then
        systemctl daemon-reload && systemctl restart ssh.socket
    else
        systemctl reload ssh.service
    fi
}

ssh_listening() {
    local sockets
    sockets=$(ss -H -ltn "sport = :$1") || return
    [[ -n "$sockets" ]]
}

ssh_auth_reload() {
    if systemctl is-active --quiet ssh.service; then
        systemctl reload ssh.service
    else
        systemctl is-active --quiet ssh.socket
    fi
}

if [[ "$mode" == admin-add ]]; then
    command -v visudo >/dev/null || die "сначала запустите packages"
    [[ -f "$admin_key_file" && -r "$admin_key_file" ]] || die "файл публичного ключа недоступен"
    mapfile -t supplied_keys < "$admin_key_file"
    ((${#supplied_keys[@]} == 1)) &&
        [[ "${supplied_keys[0]}" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)[[:blank:]]+[A-Za-z0-9+/]+=*([[:blank:]].*)?$ ]] ||
        die "нужна одна строка публичного ключа OpenSSH"
    ssh-keygen -l -f "$admin_key_file" >/dev/null || die "публичный ключ не прошёл проверку"
    [[ ! -e "$admin_state" ]] || die "администратор уже задан"
    ! getent passwd "$admin_user" >/dev/null || die "учётная запись уже существует"
    [[ ! -e "/etc/sudoers.d/spaceguard-vps-$admin_user" ]] || die "правило sudo уже существует"
    local_rule=$(mktemp "$state/sudo.XXXXXXXX")
    printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$admin_user" > "$local_rule"
    visudo -cf "$local_rule" >/dev/null
    useradd --create-home --user-group --shell /bin/bash "$admin_user"
    home_dir=$(getent passwd "$admin_user" | cut -d: -f6)
    [[ -n "$home_dir" && -d "$home_dir" ]] || die "не найден домашний каталог администратора"
    install -d -m 700 -o "$admin_user" -g "$admin_user" "$home_dir/.ssh"
    key_copy=$(mktemp "$state/key.XXXXXXXX")
    printf '%s\n' "${supplied_keys[0]}" > "$key_copy"
    install -m 600 -o "$admin_user" -g "$admin_user" -- "$key_copy" "$home_dir/.ssh/authorized_keys"
    rm -f -- "$key_copy"
    install -m 440 -- "$local_rule" "/etc/sudoers.d/spaceguard-vps-$admin_user"
    rm -f -- "$local_rule"
    printf '%s\n' "$admin_user" > "$admin_state"
    printf 'Администратор %s создан. Подключитесь по SSH с его ключом и проверьте sudo -n true.\n' "$admin_user"
    exit 0
fi

if [[ "$mode" == admin-lock || "$mode" == admin-unlock ]]; then
    command -v sshd >/dev/null || die "требуется OpenSSH Server"
    [[ -d /etc/ssh/sshd_config.d ]] || die "отсутствует каталог конфигурации OpenSSH"
    sshd -t
    if [[ "$mode" == admin-unlock ]]; then
        [[ -f "$admin_dropin" ]] || die "ограничения этого модуля не установлены"
        saved=$(mktemp "$state/ssh-access.XXXXXXXX")
        mv -- "$admin_dropin" "$saved"
        if ! sshd -t || ! ssh_auth_reload; then
            mv -- "$saved" "$admin_dropin"
            ssh_auth_reload || true
            die "не удалось восстановить прежние настройки SSH"
        fi
        printf 'Ограничения модуля сняты. Копия: %s\n' "$saved"
        exit 0
    fi

    ssh_local_port
    [[ -r "$admin_state" ]] || die "сначала создайте администратора через admin-add"
    admin_user=$(<"$admin_state")
    [[ "${SUDO_USER:-}" == "$admin_user" ]] || die "войдите по SSH новым администратором и запустите команду через sudo"
    [[ ! -e "$admin_dropin" ]] || die "ограничения уже установлены"
    read -r _ _ local_ip _ <<< "$SSH_CONNECTION"
    [[ "$local_ip" =~ ^[0-9A-Fa-f:.]+$ ]] || die "не удалось определить адрес SSH"
    printf 'PubkeyAuthentication yes\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin no\n' > "$admin_dropin"
    effective_admin=$(sshd -T -C "user=$admin_user,host=$admin_source,addr=$admin_source,laddr=$local_ip,lport=$current_port") || effective_admin=
    effective_root=$(sshd -T -C "user=root,host=$admin_source,addr=$admin_source,laddr=$local_ip,lport=$current_port") || effective_root=
    if ! sshd -t || ! grep -Fxq 'pubkeyauthentication yes' <<< "$effective_admin" ||
       ! grep -Fxq 'passwordauthentication no' <<< "$effective_admin" ||
       ! grep -Fxq 'kbdinteractiveauthentication no' <<< "$effective_admin" ||
       ! grep -Eq '^authenticationmethods (any|publickey)$' <<< "$effective_admin" ||
       ! grep -Fxq 'permitrootlogin no' <<< "$effective_root" ||
       ! ssh_auth_reload; then
        rm -f -- "$admin_dropin"
        ssh_auth_reload || true
        die "OpenSSH не применил ограничения, созданный файл удалён"
    fi
    printf 'Прямой вход root и SSH-аутентификация паролем отключены.\n'
    exit 0
fi

if [[ "$mode" == packages ]]; then
    command -v apt-get >/dev/null || die "требуется Debian или Ubuntu"
    apt-get -o DPkg::Lock::Timeout=300 update
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y \
        ufw fail2ban sudo curl ca-certificates iproute2 procps
    exit 0
fi

if [[ "$mode" == confirm-firewall ]]; then
    ssh_local_port
    [[ -r "$ssh_state" ]] || die "нет незавершённого переноса SSH"
    read -r old_port target_port < "$ssh_state"
    [[ "$current_port" == "$target_port" ]] || die "подключитесь через новый SSH-порт"
    systemctl is-active --quiet "$firewall_timer.timer" || die "таймер отката уже истёк или не запущен"
    systemctl stop "$firewall_timer.timer"
    ufw status
    exit 0
fi

if [[ "$mode" == secure || "$mode" == finish-ssh ]]; then
    ssh_local_port
    command -v ufw >/dev/null || die "сначала запустите packages"
    command -v sshd >/dev/null || die "требуется OpenSSH Server"
    [[ -d /etc/ssh/sshd_config.d ]] || die "отсутствует каталог конфигурации OpenSSH"
    sshd -t
    if systemctl is-active --quiet ssh.socket; then
        [[ -x /usr/lib/systemd/system-generators/sshd-socket-generator ||
           -x /lib/systemd/system-generators/sshd-socket-generator ]] ||
            die "ssh.socket не поддерживает перенос портов из sshd_config"
    else
        systemctl is-active --quiet ssh.service || die "ssh.service не запущен"
    fi

    backup=$(mktemp -d "$state/security.XXXXXXXX")
    if [[ -f "$ssh_dropin" ]]; then cp -p -- "$ssh_dropin" "$backup/ssh.conf"; fi
    cp -a -- /etc/ufw "$backup/ufw"
    if [[ -f /etc/default/ufw ]]; then cp -p -- /etc/default/ufw "$backup/ufw-default"; fi

    if [[ "$mode" == secure && -f "$ssh_state" ]]; then
        die "сначала завершите предыдущий перенос SSH"
    fi
    if [[ "$mode" == secure ]]; then
        [[ -n "$new_port" && "$new_port" != "$current_port" ]] || die "укажите новый свободный SSH-порт"
        ! ssh_listening "$new_port" || die "новый порт уже занят"
        ssh_listening "$current_port" || die "текущий SSH-listener не найден"
        printf 'Port %s\nPort %s\n' "$current_port" "$new_port" > "$ssh_dropin"
        if ! sshd -t || ! sshd -T | grep -Fxq "port $new_port"; then
            if [[ -f "$backup/ssh.conf" ]]; then cp -p -- "$backup/ssh.conf" "$ssh_dropin"; else rm -f -- "$ssh_dropin"; fi
            die "OpenSSH не принял новый порт"
        fi
        if ! ufw insert 1 allow from "$admin_source" to any port "$current_port" proto tcp ||
           ! ufw insert 1 limit from "$admin_source" to any port "$new_port" proto tcp ||
           ! ssh_reload || ! ssh_listening "$new_port" || ! ssh_listening "$current_port"; then
            if [[ -f "$backup/ssh.conf" ]]; then cp -p -- "$backup/ssh.conf" "$ssh_dropin"; else rm -f -- "$ssh_dropin"; fi
            ssh_reload || true
            die "SSH-перенос прерван; проверьте UFW, его копия: $backup"
        fi
        printf '%s %s\n' "$current_port" "$new_port" > "$ssh_state"
        for rule in "${ports[@]}"; do
            ufw allow "$rule"
        done
        if [[ "$profile" == spaceguard-vpn ]]; then
            for port in "${panel_ports[@]}"; do
                ufw allow from "$panel_source" to any port "$port" proto tcp
            done
            ufw allow from "$monitor_source" to any port "$monitor_port" proto tcp
        fi
        if ((enable_ufw)); then
            ufw_status=$(LC_ALL=C ufw status) || die "не удалось прочитать состояние UFW"
        fi
        if ((enable_ufw)) && grep -Fxq 'Status: inactive' <<< "$ufw_status"; then
            systemd-run --quiet --unit="$firewall_timer" --on-active=5min "$(command -v ufw)" --force disable
            ufw --force enable
            printf 'UFW включён на 5 минут. Зайдите на новый порт и выполните confirm-firewall.\n'
        fi
        printf 'Подключитесь на порт %s и выполните finish-ssh. Копия настроек: %s\n' "$new_port" "$backup"
        exit 0
    fi

    [[ -f "$ssh_state" && -f "$backup/ssh.conf" ]] || die "нет незавершённого переноса SSH"
    read -r old_port target_port < "$ssh_state"
    [[ "$current_port" == "$target_port" && "$old_port" =~ ^[1-9][0-9]{0,4}$ ]] ||
        die "подключитесь через новый SSH-порт"
    ! systemctl is-active --quiet "$firewall_timer.timer" || die "сначала выполните confirm-firewall"
    printf 'Port %s\n' "$target_port" > "$ssh_dropin"
    effective=$(sshd -T) || effective=
    if [[ -z "$effective" ]] || grep -Fxq "port $old_port" <<< "$effective" ||
       ! ssh_reload || ! ssh_listening "$target_port" || ssh_listening "$old_port"; then
        cp -p -- "$backup/ssh.conf" "$ssh_dropin"
        ssh_reload || true
        die "перенос не завершён: проверьте другие Port/ListenAddress и конфигурацию ssh.socket"
    fi
    rm -- "$ssh_state"
    printf 'SSH слушает новый порт %s. Копия настроек: %s\n' "$target_port" "$backup"
    exit 0
fi

rps_unit=spaceguard-vps-rps.service
rps_unit_path=/etc/systemd/system/$rps_unit
rps_runner=/usr/local/libexec/spaceguard-vps
modules_config=/etc/modules-load.d/spaceguard-vps.conf

rps_plan() {
    local cpu_list first last cpu word=0 count=0 range piece limit
    local -a ranges words=()
    rps_queues=()
    if [[ -z "$interface" ]]; then
        interface=$(ip -o route show default | awk '{for (i=1; i<NF; i++) if ($i=="dev") {print $(i+1); exit}}')
    fi
    if [[ -z "$interface" ]]; then
        printf 'RPS/RFS: интерфейс маршрута по умолчанию пока отсутствует.\n'
        return
    fi
    shopt -s nullglob
    local -a queues=(/sys/class/net/"$interface"/queues/rx-*)
    cpu_list=$(</sys/devices/system/cpu/online)
    limit=$(nproc)
    ((limit <= 32)) || limit=32
    IFS=, read -ra ranges <<< "$cpu_list"
    for range in "${ranges[@]}"; do
        first=${range%-*}
        last=${range##*-}
        for ((cpu=first; cpu<=last; cpu++)); do
            word=$((cpu / 32))
            words[word]=$((${words[word]:-0} | 1 << (cpu % 32)))
            count=$((count + 1))
            if ((count >= limit)); then break 2; fi
        done
    done
    if ((${#queues[@]} == 0)) ||
       [[ ! -r /proc/sys/net/core/rps_sock_flow_entries ||
          ! -r "${queues[0]}/rps_flow_cnt" || ! -r "${queues[0]}/rps_cpus" ]]; then
        printf 'RPS/RFS: интерфейс %s не предоставляет настройки RX.\n' "$interface"
        return
    fi
    rps_queues=("${queues[@]}")
    if ((count < 2 || ${#queues[@]} >= count)); then
        rps_mask=0
        rfs_global=0
        rfs_queue=0
        printf 'RPS/RFS: отключение на %s (CPU: %s, RX-очередей: %s).\n' "$interface" "$count" "${#queues[@]}"
        return
    fi
    printf -v rps_mask '%x' "${words[word]}"
    while ((word > 0)); do
        word=$((word - 1))
        printf -v piece '%08x' "${words[word]:-0}"
        rps_mask+=,$piece
    done
    rfs_global=32768
    rfs_queue=$((32768 / ${#rps_queues[@]}))
    printf 'RPS/RFS: %s, маска %s, RFS %s на очередь.\n' "$interface" "$rps_mask" "$rfs_queue"
}

rps_apply() {
    local queue
    ((${#rps_queues[@]})) || return 0
    sysctl -qw "net.core.rps_sock_flow_entries=$rfs_global"
    for queue in "${rps_queues[@]}"; do
        printf '%s\n' "$rps_mask" > "$queue/rps_cpus"
        existing=$(<"$queue/rps_flow_cnt")
        if ((existing < rfs_queue)); then
            printf '%s\n' "$rfs_queue" > "$queue/rps_flow_cnt"
        fi
    done
}

if [[ "$mode" == rps-boot ]]; then
    rps_plan
    rps_apply
    exit 0
fi

restore() {
    local dir=$1 key value failed=0
    if [[ -f "$dir/config" ]]; then
        cp -p -- "$dir/config" "$config" || failed=1
    else
        rm -f -- "$config" || failed=1
    fi
    if [[ -f "$dir/modules-managed" ]]; then
        if [[ -f "$dir/modules" ]]; then
            cp -p -- "$dir/modules" "$modules_config" || failed=1
        else
            rm -f -- "$modules_config" || failed=1
        fi
    fi
    while IFS=$'\t' read -r key value; do
        sysctl -qw "$key=$value" || failed=1
    done < "$dir/sysctl"
    if [[ -f "$dir/rps-service" ]]; then
        systemctl disable "$rps_unit" >/dev/null 2>&1 || true
        for key in unit runner; do
            if [[ "$key" == unit ]]; then value=$rps_unit_path; else value=$rps_runner; fi
            if [[ -f "$dir/$key" ]]; then
                cp -p -- "$dir/$key" "$value" || failed=1
            else
                rm -f -- "$value" || failed=1
            fi
        done
        systemctl daemon-reload || failed=1
        if [[ -f "$dir/rps-enabled" ]]; then systemctl enable "$rps_unit" || failed=1; fi
    fi
    if [[ -f "$dir/rps-queues" && $(cat /proc/sys/kernel/random/boot_id) == "$(cat "$dir/boot")" ]]; then
        while IFS=$'\t' read -r key value; do
            if [[ $(cat "${key%/queues/*}/ifindex" 2>/dev/null) == "$(cat "$dir/ifindex")" ]]; then
                printf '%s\n' "$value" > "$key" || failed=1
            fi
        done < "$dir/rps-queues"
        sysctl -qw "net.core.rps_sock_flow_entries=$(cat "$dir/rfs-global")" || failed=1
    fi
    return "$failed"
}

if [[ "$mode" == rollback ]]; then
    [[ -L "$state/latest" ]] || die "резервная копия отсутствует"
    restore "$state/latest" || die "откат неполный, резервная копия сохранена"
    rm -- "$state/latest"
    printf 'Предыдущие настройки восстановлены.\n'
    exit 0
fi

if [[ $(uname -m) == x86_64 ]]; then
    awk '/^flags[[:space:]]*:/ {
        for (i = 3; i <= NF; i++) flags[$i] = 1
        n = split("ssse3 avx2 bmi2 aes pclmulqdq", wanted, " ")
        for (i = 1; i <= n; i++)
            printf "%s=%s%s", wanted[i], (wanted[i] in flags ? "yes" : "no"), (i == n ? "\n" : " ")
        exit
    }' /proc/cpuinfo
fi

if [[ "$mode" == check ]]; then
    sysctl net.core.default_qdisc net.ipv4.tcp_congestion_control net.core.netdev_max_backlog \
        net.core.rmem_max net.core.wmem_max net.core.somaxconn net.ipv4.tcp_max_syn_backlog fs.file-max
    sysctl net.ipv4.tcp_fin_timeout net.ipv4.tcp_keepalive_time net.ipv4.tcp_keepalive_intvl net.ipv4.tcp_keepalive_probes
    if [[ -r /proc/sys/net/netfilter/nf_conntrack_max ]]; then
        sysctl net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_tcp_timeout_established \
            net.netfilter.nf_conntrack_udp_timeout net.netfilter.nf_conntrack_udp_timeout_stream
    fi
    if ((EUID == 0)) && command -v sshd >/dev/null; then
        sshd -T | awk '$1 == "port" || $1 == "listenaddress"'
    fi
    if ((EUID == 0)) && command -v ufw >/dev/null; then
        ufw_report=$(LC_ALL=C ufw status verbose)
        printf '%s\n' "$ufw_report"
        if grep -Fxq 'Status: active' <<< "$ufw_report"; then
            awk '
                function includes_port(token, port, parts) {
                    if (token ~ /^[0-9]+$/) return token + 0 == port
                    if (token !~ /^[0-9]+:[0-9]+$/) return 0
                    split(token, parts, ":")
                    return parts[1] + 0 <= port && port <= parts[2] + 0
                }
                /^Default: allow \(incoming\)/ { print "WARN: UFW разрешает входящий трафик по умолчанию" }
                /[[:space:]](ALLOW|LIMIT)( IN)?[[:space:]]+(Anywhere|0\.0\.0\.0\/0|::\/0)( \(v6\))?([[:space:]]|$)/ {
                    if ($0 ~ / on tailscale0[[:space:]]/) next
                    if ($1 == "Anywhere") {
                        print "WARN: широкое входящее правило UFW: " $0
                        next
                    }
                    if ($1 ~ /\/udp$/) next
                    split($1, service, "/")
                    if (includes_port(service[1], 9100) || includes_port(service[1], 62050) || includes_port(service[1], 62051))
                        print "WARN: широкое правило для служебного порта: " $0
                }
            ' <<< "$ufw_report"
        fi
    fi
    if command -v systemctl >/dev/null; then
        printf 'Fail2ban: '
        systemctl is-active fail2ban || true
    fi
    exit 0
fi

# Use explicit floors for capacity and exact values for timers and switches.
settings=(
    'net.core.default_qdisc=fq'
    'net.ipv4.tcp_congestion_control=bbr'
    'net.core.netdev_max_backlog>=16384'
    'net.core.rmem_max>=16777216'
    'net.core.wmem_max>=16777216'
    'net.ipv4.tcp_rmem=4096 131072 16777216'
    'net.ipv4.tcp_wmem=4096 16384 16777216'
    'net.core.somaxconn=8192'
    'net.ipv4.tcp_max_syn_backlog>=8192'
    'net.ipv4.tcp_max_tw_buckets>=262144'
    'fs.file-max=1048576'
    'net.ipv4.tcp_fin_timeout=15'
    'net.ipv4.tcp_keepalive_time=600'
    'net.ipv4.tcp_keepalive_intvl=30'
    'net.ipv4.tcp_keepalive_probes=5'
    'net.ipv4.tcp_tw_reuse=1'
    'net.ipv4.tcp_slow_start_after_idle=0'
    'net.ipv4.tcp_mtu_probing=1'
    'net.ipv4.tcp_fastopen=3'
    'net.ipv4.tcp_syncookies=1'
    'net.ipv4.icmp_echo_ignore_all=1'
    'vm.swappiness=10'
    'net.ipv4.ip_local_port_range=10000 65535'
)
if [[ -d /proc/sys/net/ipv6/conf ]]; then
    if [[ "$mode" == apply ]] &&
       ss -H -6tnp state established | awk '/sshd/ && !/::ffff:/ {found=1} END {exit !found}'; then
        die "активен SSH по IPv6; примените профиль через IPv4 или консоль"
    fi
    settings+=('net.ipv6.conf.default.disable_ipv6=1' 'net.ipv6.conf.all.disable_ipv6=1')
fi

existing_reserved=$(sysctl -n net.ipv4.ip_local_reserved_ports)
ssh_ports=$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}') || ssh_ports=
if [[ -z "$ssh_ports" ]]; then ssh_ports=22; fi
read -r _ _ _ ssh_current <<< "${SSH_CONNECTION:-}"
reserved=$(
    printf '%s\n' "$existing_reserved" "$ssh_ports" "$ssh_current" \
        80 443 4443 9100 10085 10443 10444 10445 "${panel_ports[@]}" |
        merge_reserved_ports
)
settings+=("net.ipv4.ip_local_reserved_ports=$reserved")
if [[ "$mode" == apply ]] && ! sysctl -n net.netfilter.nf_conntrack_max >/dev/null 2>&1; then
    modprobe nf_conntrack || die "не удалось загрузить nf_conntrack"
fi
conntrack_settings=(
    'net.netfilter.nf_conntrack_max=262144'
    'net.netfilter.nf_conntrack_tcp_timeout_established=86400'
)
if [[ "$mode" == apply ]] || sysctl -n net.netfilter.nf_conntrack_max >/dev/null 2>&1; then
    settings+=("${conntrack_settings[@]}")
else
    printf 'После загрузки nf_conntrack: %s\n' "${conntrack_settings[@]}"
fi

keys=()
values=()
old=()
for setting in "${settings[@]}"; do
    key=${setting%%=*}
    value=${setting#*=}
    current=$(sysctl -n "${key%>}") || die "параметр недоступен: ${key%>}"
    if [[ "$key" == *'>' ]] && ((current > value)); then
        value=$current
    elif [[ "$key" == net.ipv4.tcp_[rw]mem || "$key" == net.ipv4.ip_local_port_range ]]; then
        read -ra fields <<< "$current"
        current="${fields[*]}"
        if [[ "$key" == net.ipv4.tcp_[rw]mem ]]; then
            read -r target_low target_default target_high <<< "$value"
            if ((fields[2] > target_high)); then value="$target_low $target_default ${fields[2]}"; fi
        fi
    fi
    key=${key%>}
    keys+=("$key")
    old+=("$current")
    values+=("$value")
    printf '%s: %s -> %s\n' "$key" "$current" "$value"
done

rps_override=$interface
rps_plan

[[ "$mode" == apply ]] || exit 0

# BBR may be built in. Check availability even if modprobe returns an error.
modprobe tcp_bbr 2>/dev/null || true
[[ " $(sysctl -n net.ipv4.tcp_available_congestion_control) " == *' bbr '* ]] ||
    die "BBR недоступен в текущем ядре"

backup=$(mktemp -d "$state/run.XXXXXXXX")
[[ ! -e "$config" ]] || cp -p -- "$config" "$backup/config"
: > "$backup/modules-managed"
if [[ -f "$modules_config" ]]; then cp -p -- "$modules_config" "$backup/modules"; fi
for i in "${!keys[@]}"; do
    printf '%s\t%s\n' "${keys[i]}" "${old[i]}"
done > "$backup/sysctl"
command -v systemctl >/dev/null || die "для запуска RPS/RFS при загрузке нужен systemd"
: > "$backup/rps-service"
if [[ -f "$rps_unit_path" ]]; then cp -p -- "$rps_unit_path" "$backup/unit"; fi
if [[ -f "$rps_runner" ]]; then cp -p -- "$rps_runner" "$backup/runner"; fi
if systemctl is-enabled --quiet "$rps_unit"; then : > "$backup/rps-enabled"; fi
if ((${#rps_queues[@]})); then
    cat /proc/sys/kernel/random/boot_id > "$backup/boot"
    cat "/sys/class/net/$interface/ifindex" > "$backup/ifindex"
    cat /proc/sys/net/core/rps_sock_flow_entries > "$backup/rfs-global"
    for queue in "${rps_queues[@]}"; do
        for setting in rps_cpus rps_flow_cnt; do
            printf '%s\t%s\n' "$queue/$setting" "$(<"$queue/$setting")"
        done
    done > "$backup/rps-queues"
fi
cat > "$backup/new-unit" <<EOF
[Unit]
Description=SpaceGuard VPS receive packet and flow steering
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$rps_runner rps-boot${rps_override:+ --rps $rps_override}

[Install]
WantedBy=multi-user.target
EOF

temp=$(mktemp "${config}.XXXXXXXX")
abort_apply() {
    local status=$?
    trap - EXIT
    rm -f -- "$temp" "$backup/latest"
    if ! restore "$backup"; then
        printf 'Откат неполный. Резервная копия: %s\n' "$backup" >&2
    fi
    exit "$status"
}
trap abort_apply EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for i in "${!keys[@]}"; do
    printf '%s = %s\n' "${keys[i]}" "${values[i]}"
done >> "$temp"
unchanged=1
if ! cmp -s -- "$temp" "$config" ||
   ! cmp -s -- "$backup/new-unit" "$rps_unit_path" ||
   ! cmp -s -- "$0" "$rps_runner" ||
   [[ ! -f "$backup/rps-enabled" || ! -f "$modules_config" ]] ||
   [[ $(<"$modules_config") != nf_conntrack ]]; then
    unchanged=0
fi
for i in "${!keys[@]}"; do
    if [[ ${old[i]} != "${values[i]}" ]]; then unchanged=0; fi
    sysctl -qw "${keys[i]}=${values[i]}"
done
rps_apply
if [[ -f "$backup/rps-queues" ]]; then
    while IFS=$'\t' read -r key value; do
        if [[ $(<"$key") != "$value" ]]; then unchanged=0; fi
    done < "$backup/rps-queues"
    if [[ $(</proc/sys/net/core/rps_sock_flow_entries) != "$(cat "$backup/rfs-global")" ]]; then unchanged=0; fi
fi
if ((unchanged)); then
    trap - EXIT INT TERM
    rm -f -- "$temp"
    printf 'Настройки уже применены.\n'
    exit 0
fi
if ! cmp -s -- "$0" "$rps_runner"; then
    install -D -m 755 -- "$0" "$rps_runner"
fi
install -m 644 -- "$backup/new-unit" "$rps_unit_path"
systemctl daemon-reload
systemctl enable "$rps_unit"
printf '%s\n' nf_conntrack > "$backup/new-modules"
install -m 644 -- "$backup/new-modules" "$modules_config"
chmod 644 "$temp"
mv -f -- "$temp" "$config"
ln -s -- "$backup" "$backup/latest"
mv -Tf -- "$backup/latest" "$state/latest"
trap - EXIT INT TERM
printf 'Настройки применены. Резервная копия: %s\n' "$backup"
