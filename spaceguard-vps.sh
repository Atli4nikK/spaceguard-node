#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
set -euo pipefail

config=/etc/sysctl.d/90-spaceguard-vps.conf
state=/var/backups/spaceguard-vps
mode=${1:---help}
if (($#)); then shift; fi
udp=0
limits=0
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
spaceguard-vps.sh plan|apply [--udp-buffers] [--limits] [--rps INTERFACE]
spaceguard-vps.sh rollback
spaceguard-vps.sh packages
spaceguard-vps.sh check
spaceguard-vps.sh secure --ssh-port PORT [--allow PORT/tcp|PORT/udp] [--enable-ufw]
spaceguard-vps.sh secure --profile spaceguard-vpn --ssh-port PORT --panel-source IP [--monitor-source IP] [--enable-ufw]
spaceguard-vps.sh confirm-firewall
spaceguard-vps.sh finish-ssh

plan          Показать план и CPU-флаги без изменений.
apply         Применить настройки ядра и сохранить резервную копию.
rollback      Восстановить состояние до последнего apply.
check         Показать системные настройки, SSH, UFW и Fail2ban.
packages      Установить UFW, Fail2ban и системные утилиты из APT.
secure        Открыть новый SSH-порт рядом со старым и подготовить правила UFW.
confirm-firewall  Подтвердить включение UFW из новой SSH-сессии.
finish-ssh    Закрыть старый SSH-listener после входа на новый порт.
--limits      Поднять лимиты очередей соединений и файловых дескрипторов ядра.
--udp-buffers Повысить потолки сокетных буферов до 8 МиБ, если сейчас они ниже.
--rps IFACE   Включить RPS до перезагрузки на одной RX-очереди указанного интерфейса.
EOF
}

case "$mode" in
    -h|--help) usage; exit 0 ;;
    plan|apply|rollback|packages|check|secure|finish-ssh|confirm-firewall) ;;
    *) die "ожидается plan, apply или rollback" ;;
esac
while (($#)); do
    [[ "$mode" == plan || "$mode" == apply || "$mode" == secure ]] || die "$mode не принимает параметры"
    case "$1" in
        --udp-buffers) [[ "$mode" != secure ]] || die "параметр доступен в plan/apply"; udp=1 ;;
        --limits) [[ "$mode" != secure ]] || die "параметр доступен в plan/apply"; limits=1 ;;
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
            [[ "$mode" != secure ]] || die "параметр доступен в plan/apply"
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

if [[ "$mode" == packages ]]; then
    command -v apt-get >/dev/null || die "требуется Debian или Ubuntu"
    apt-get -o DPkg::Lock::Timeout=300 update
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y \
        ufw fail2ban curl ca-certificates iproute2 procps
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

restore() {
    local dir=$1 key value failed=0
    if [[ -f "$dir/config" ]]; then
        cp -p -- "$dir/config" "$config" || failed=1
    else
        rm -f -- "$config" || failed=1
    fi
    while IFS=$'\t' read -r key value; do
        sysctl -qw "$key=$value" || failed=1
    done < "$dir/sysctl"
    if [[ -f "$dir/rps" && $(cat /proc/sys/kernel/random/boot_id) == "$(cat "$dir/boot")" ]]; then
        IFS=$'\t' read -r key value < "$dir/rps"
        if [[ $(cat "${key%/queues/*}/ifindex" 2>/dev/null) == "$(cat "$dir/ifindex")" ]]; then
            printf '%s\n' "$value" > "$key" || failed=1
        else
            printf 'Интерфейс RPS изменился, маска пропущена.\n' >&2
        fi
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
    if [[ -r /proc/sys/net/netfilter/nf_conntrack_max ]]; then sysctl net.netfilter.nf_conntrack_max; fi
    if ((EUID == 0)) && command -v sshd >/dev/null; then
        sshd -T | awk '$1 == "port" || $1 == "listenaddress"'
    fi
    if ((EUID == 0)) && command -v ufw >/dev/null; then ufw status; fi
    if command -v systemctl >/dev/null; then
        printf 'Fail2ban: '
        systemctl is-active fail2ban || true
    fi
    exit 0
fi

keys=(net.core.default_qdisc net.ipv4.tcp_congestion_control net.core.netdev_max_backlog)
values=(fq bbr 16384)
if ((limits)); then
    keys+=(net.core.somaxconn net.ipv4.tcp_max_syn_backlog fs.file-max)
    values+=(65535 8192 2097152)
    if [[ -r /proc/sys/net/netfilter/nf_conntrack_max ]]; then
        keys+=(net.netfilter.nf_conntrack_max)
        values+=(131072)
    fi
fi
if ((udp)); then
    keys+=(net.core.rmem_max net.core.wmem_max)
    values+=(8388608 8388608)
fi

old=()
for i in "${!keys[@]}"; do
    old[i]=$(sysctl -n "${keys[i]}") || die "параметр недоступен: ${keys[i]}"
    if [[ ${values[i]} =~ ^[0-9]+$ ]] && ((old[i] > values[i])); then
        values[i]=${old[i]}
    fi
    printf '%s: %s -> %s\n' "${keys[i]}" "${old[i]}" "${values[i]}"
done

rps_path=
if [[ -n "$interface" ]]; then
    shopt -s nullglob
    queues=(/sys/class/net/"$interface"/queues/rx-*)
    ((${#queues[@]} == 1)) || die "RPS доступен только при одной RX-очереди"
    rps_path=${queues[0]}/rps_cpus
    [[ -r "$rps_path" ]] || die "ядро не предоставляет RPS"
    rps_old=$(<"$rps_path")
    cpu_list=$(</sys/devices/system/cpu/online)
    IFS=, read -ra ranges <<< "$cpu_list"
    words=()
    count=0
    for range in "${ranges[@]}"; do
        first=${range%-*}
        last=${range##*-}
        for ((cpu=first; cpu<=last; cpu++)); do
            word=$((cpu / 32))
            words[word]=$((${words[word]:-0} | 1 << (cpu % 32)))
            count=$((count + 1))
        done
    done
    ((count > 1)) || die "RPS требует больше одного онлайн-CPU"
    printf -v mask '%x' "${words[word]}"
    while ((word > 0)); do
        word=$((word - 1))
        printf -v piece '%08x' "${words[word]:-0}"
        mask+=,$piece
    done
    printf 'RPS %s: %s -> %s (до перезагрузки)\n' "$interface" "$rps_old" "$mask"
fi

[[ "$mode" == apply ]] || exit 0

# BBR may be built in. Check availability even if modprobe returns an error.
modprobe tcp_bbr 2>/dev/null || true
[[ " $(sysctl -n net.ipv4.tcp_available_congestion_control) " == *' bbr '* ]] ||
    die "BBR недоступен в текущем ядре"

backup=$(mktemp -d "$state/run.XXXXXXXX")
[[ ! -e "$config" ]] || cp -p -- "$config" "$backup/config"
for i in "${!keys[@]}"; do
    printf '%s\t%s\n' "${keys[i]}" "${old[i]}"
done > "$backup/sysctl"
if [[ -n "$rps_path" ]]; then
    cat /proc/sys/kernel/random/boot_id > "$backup/boot"
    cat "/sys/class/net/$interface/ifindex" > "$backup/ifindex"
    printf '%s\t%s\n' "$rps_path" "$rps_old" > "$backup/rps"
fi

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
# Preserve optional keys already managed by this script.
if [[ -f "$config" ]]; then
    awk -v managed="${keys[*]}" '
        BEGIN { count = split(managed, list); for (i = 1; i <= count; i++) replace[list[i]] = 1 }
        $2 == "=" && $3 ~ /^[0-9]+$/ && !($1 in replace) { print }
    ' "$config" >> "$temp"
fi
for i in "${!keys[@]}"; do
    printf '%s = %s\n' "${keys[i]}" "${values[i]}"
done >> "$temp"
sysctl -q -p "$temp"
if [[ -n "$rps_path" ]]; then
    printf '%s\n' "$mask" > "$rps_path"
fi
if [[ -f "$config" ]] && cmp -s -- "$temp" "$config" && [[ -z "$rps_path" || "$rps_old" == "$(<"$rps_path")" ]]; then
    unchanged=1
    for i in "${!keys[@]}"; do
        if [[ ${old[i]} != "${values[i]}" ]]; then unchanged=0; fi
    done
    if ((unchanged)); then
        trap - EXIT INT TERM
        rm -f -- "$temp"
        printf 'Настройки уже применены.\n'
        exit 0
    fi
fi
chmod 644 "$temp"
mv -f -- "$temp" "$config"
ln -s -- "$backup" "$backup/latest"
mv -Tf -- "$backup/latest" "$state/latest"
trap - EXIT INT TERM
printf 'Настройки применены. Резервная копия: %s\n' "$backup"
