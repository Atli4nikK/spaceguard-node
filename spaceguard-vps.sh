#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
set -euo pipefail

config=/etc/sysctl.d/90-spaceguard-vps.conf
state=/var/backups/spaceguard-vps
mode=${1:---help}
if (($#)); then shift; fi
udp=0
interface=
die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'EOF'
spaceguard-vps.sh plan|apply [--udp-buffers] [--rps INTERFACE]
spaceguard-vps.sh rollback

plan          Показать план и CPU-флаги без изменений.
apply         Применить настройки ядра и сохранить резервную копию.
rollback      Восстановить состояние до последнего apply.
--udp-buffers Повысить потолки сокетных буферов до 8 МиБ, если сейчас они ниже.
--rps IFACE   Включить RPS до перезагрузки на одной RX-очереди указанного интерфейса.
EOF
}

case "$mode" in
    -h|--help) usage; exit 0 ;;
    plan|apply|rollback) ;;
    *) die "ожидается plan, apply или rollback" ;;
esac
while (($#)); do
    [[ "$mode" != rollback ]] || die "rollback не принимает параметры"
    case "$1" in
        --udp-buffers) udp=1 ;;
        --rps)
            [[ ${2:-} =~ ^[[:alnum:]_][[:alnum:]_.-]{0,14}$ ]] || die "укажите сетевой интерфейс"
            interface=$2
            shift ;;
        *) die "неизвестный параметр: $1" ;;
    esac
    shift
done

[[ $(uname -s) == Linux ]] || die "требуется Linux"
if [[ "$mode" != plan ]]; then
    ((EUID == 0)) || die "требуются права root"
    umask 077
    install -d -m 700 "$state"
    exec 9>"$state/lock"
    flock -n 9 || die "уже выполняется другая операция"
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

keys=(net.core.default_qdisc net.ipv4.tcp_congestion_control net.core.netdev_max_backlog)
values=(fq bbr 16384)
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
if [[ -f "$config" && "$udp" == 0 ]]; then
    awk '/^net\.core\.[rw]mem_max = [0-9]+$/' "$config" >> "$temp"
fi
for i in "${!keys[@]}"; do
    printf '%s = %s\n' "${keys[i]}" "${values[i]}"
done >> "$temp"
for i in "${!keys[@]}"; do
    sysctl -qw "${keys[i]}=${values[i]}"
done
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
