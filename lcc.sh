#!/usr/bin/env bash
# LCC: LANケーブル・ハブの通信速度を測る。
# 2台のUbuntu 24.04で同じスクリプトを起動し、どちらからでも計測できる。
#
# 使い方: ./lcc.sh [-t 秒数] [-y] <インターフェース名>
#         ./lcc.sh -p 相手IP [-m 経路の上限Mbps] [-t 秒数] [-y] <インターフェース名>
#                        （既存のLANのまま、ハブ経由で計測する）
#         ./lcc.sh -l    （有線ポートの一覧と対応速度を表示するだけ）

set -uo pipefail
export LC_ALL=C.UTF-8   # nmcli・ethtool・pingの出力を英語に固定して解析する

readonly PROFILE_NAME="lcc-cable-checker"
readonly IPERF_PORT=5201
readonly CARRIER_TIMEOUT=20   # 差し替え後にリンクアップを待つ秒数
readonly PEER_RETRY=10        # 相手の検出を試す回数（1秒間隔）
readonly OK_RATIO=90          # 実測がリンク速度の何%以上なら正常とみなすか
readonly LAN_TIMEOUT=30       # LANモードで、差し替え後に相手と通信できるまで待つ秒数
readonly LAN_PATH_MAX=1000    # LANモードで -m を省いたときの経路の上限（Mbps）

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
readonly RESULT_DIR="$SCRIPT_DIR/results"

DURATION=10
ASSUME_YES=0
IF=""
ORIG_UUID=""
ORIG_NAME=""
LCC_UUID=""
SERVER_PID=""
PEER=""
LOCAL_MAX=""
LAN_MODE=0    # 1なら既存のLANのまま、-p で指定した相手と計測する
PATH_MAX=""   # LANモードの経路の上限（Mbps）。実測の判定に使う
CLEANED=0

usage() {
    cat <<EOF
使い方: $0 [-t 秒数] [-y] <インターフェース名>
        $0 -p 相手IP [-m 経路の上限Mbps] [-t 秒数] [-y] <インターフェース名>
        $0 -l

  -l       有線ポートの一覧と対応速度を表示する。設定は何も変えない
  -p IP    LANモード。接続を切り替えず、今のLANのままハブ経由で相手のIPv4アドレスと計測する
  -m Mbps  LANモードで、経路のどこか（ハブや相手のPC）が出せる上限。
           実測がこの値の${OK_RATIO}%未満なら不良とみなす（既定: $LAN_PATH_MAX）
  -t 秒数  iperf3の1方向あたりの計測秒数（既定: $DURATION）
  -y       開始前の確認を省く

2台のPCで同じように起動する。どちらのPCからでも計測を始められる。
LANモードでは、検査するケーブルを差し替える側のPCから計測を始める。
インターフェース名は ip -br link で確認する。
EOF
}

die() {
    echo "エラー: $*" >&2
    exit 1
}

# ---------- 起動時の確認 ----------

check_commands() {
    local missing=() c
    local cmds=(iperf3 ethtool jq ping ip ss timeout findmnt)
    ((LAN_MODE)) || cmds+=(nmcli)   # LANモードは接続を切り替えないのでnmcliは要らない
    for c in "${cmds[@]}"; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    if ((${#missing[@]})); then
        echo "足りないコマンド: ${missing[*]}" >&2
        echo "次で入れる: sudo apt install iperf3 ethtool jq" >&2
        [[ " ${missing[*]} " == *" nmcli "* ]] &&
            echo "nmcliが無いPCでは -p 相手IP を付けてLANモードで動かす" >&2
        exit 1
    fi
}

check_interface() {
    [[ -d /sys/class/net/$IF ]] || die "インターフェース $IF が無い。ip -br link で確認しろ"
    [[ -d /sys/class/net/$IF/wireless ]] && die "$IF は無線。有線インターフェースを指定しろ"

    # LANモードは接続を切り替えないので、NetworkManagerの管理下でなくてよい
    ((LAN_MODE)) && return

    local state
    state=$(nmcli -t -f DEVICE,STATE device status | awk -F: -v d="$IF" '$1 == d { print $2 }')
    [[ -n $state ]] || die "$IF がNetworkManagerから見えない"
    [[ $state == unmanaged ]] && die "$IF はNetworkManagerの管理外。nmcliで切り替えられないので止める"
}

# $IF を通っているネットワーク越しのマウント（NFS・SMBなど）を「マウント先（元）」の形で列挙する
mounts_via_if() {
    local src target opts addr host dev
    while read -r src target opts; do
        addr=$(grep -oE '(^|,)addr=[^,]+' <<<"$opts" | head -n 1 | cut -d= -f2)
        if [[ -z $addr ]]; then
            case $src in
            //*) host=${src#//}; host=${host%%/*} ;;   # //server/share
            *:*) host=${src%%:*} ;;                    # server:/path
            *) continue ;;
            esac
            host=${host#*@}   # user@server:/path（sshfs）
            addr=$(getent ahosts "$host" 2>/dev/null | awk '{ print $1; exit }')
        fi
        [[ -n $addr ]] || continue
        dev=$(ip route get "$addr" 2>/dev/null | grep -oE ' dev [^ ]+' | head -n 1 | cut -d' ' -f3)
        [[ $dev == "$IF" ]] && echo "$(printf '%b' "$target")（$src）"
    done < <(findmnt -rn -t nfs,nfs4,cifs,smb3,fuse.sshfs,glusterfs,ceph -o SOURCE,TARGET,OPTIONS)
}

# ネットワーク越しのマウントが $IF を通っていたら止める（LANモードでは注意だけ出す）。
# $IF がそのネットワークから切れると、hardマウントの /home などに
# 触ったプロセスがすべて固まり、PC全体がフリーズしたようになる
check_network_mounts() {
    local hits=()
    mapfile -t hits < <(mounts_via_if)
    ((${#hits[@]})) || return 0

    if ((LAN_MODE)); then
        echo "注意: 次のネットワークマウントが $IF を通っている:"
        printf '  %s\n' "${hits[@]}"
        echo "このPCのケーブルは差し替えるな。抜いている間、PC全体が固まる。"
        echo "検査するケーブルは相手のPC側に挿し、計測は相手のPCから始めろ。"
        return 0
    fi

    echo "エラー: 次のネットワークマウントが $IF を通っている:" >&2
    printf '  %s\n' "${hits[@]}" >&2
    cat >&2 <<EOF
計測中は $IF が元のネットワークから切れるため、これらに触ったプロセスが固まり、
PC全体がフリーズしたようになる。次のどれかで計測しろ:
  - -p 相手IP を付けてLANモードで動かし、ハブ経由で同じネットワークの相手と測る
  - USB LANアダプタなど、別の有線ポートを計測に使う
EOF
    exit 1
}

check_permissions() {
    ((EUID == 0)) && return
    local perm need
    for need in network-control settings.modify.system; do
        perm=$(nmcli -t general permissions |
            awk -F: -v p="org.freedesktop.NetworkManager.$need" '$1 == p { print $2 }')
        if [[ $perm != yes ]]; then
            die "nmcli の権限（$need）が '$perm'。このPCにログイン中のユーザーで動かすか、sudo で動かせ"
        fi
    done
}

# ---------- NICの情報 ----------

# ethtoolの出力から、指定した見出しのリンクモード一覧を取り出す
link_modes() {
    ethtool "$IF" 2>/dev/null | awk -v h="$1:" '
        index($0, h) { on = 1; sub(".*" h, ""); print; next }
        on && /:/    { exit }
        on           { print }'
}

# リンクモード一覧の最大速度（Mbps）。読めなければ空
max_speed() {
    link_modes "$1" | grep -oE '[0-9]+base' | sed 's/base$//' | sort -n | tail -n 1
}

# Mbpsを読みやすい単位にする（2500 → 2.5Gbps）
fmt_speed() {
    if (($1 >= 1000)); then
        awk -v s="$1" 'BEGIN { printf "%gGbps", s / 1000 }'
    else
        printf "%sMbps" "$1"
    fi
}

# 物理的な有線インターフェースを列挙する（仮想・無線・ループバックを除く）
wired_interfaces() {
    local path dev
    for path in /sys/class/net/*; do
        dev=${path##*/}
        [[ -e $path/device && ! -d $path/wireless ]] || continue
        [[ $(cat "$path/type" 2>/dev/null) == 1 ]] || continue
        echo "$dev"
    done
}

list_ports() {
    command -v ethtool >/dev/null 2>&1 || die "ethtool が無い。sudo apt install ethtool で入れろ"

    local IF driver max partner speed duplex found=0
    for IF in $(wired_interfaces); do
        found=1
        driver=$(ethtool -i "$IF" 2>/dev/null | awk -F': ' '$1 == "driver" { print $2 }')
        max=$(max_speed "Supported link modes")

        echo "$IF（ドライバ: ${driver:-不明}）"
        if [[ -n $max ]]; then
            echo "  最大速度: $(fmt_speed "$max")"
            echo "  対応モード: $(link_modes "Supported link modes" | xargs)"
        else
            echo "  最大速度: 読めない"
        fi

        if [[ $(cat "/sys/class/net/$IF/carrier" 2>/dev/null) == 1 ]]; then
            speed=$(cat "/sys/class/net/$IF/speed" 2>/dev/null || echo -1)
            duplex=$(cat "/sys/class/net/$IF/duplex" 2>/dev/null || echo unknown)
            partner=$(max_speed "Link partner advertised link modes")
            echo "  状態: リンク中 $(fmt_speed "$speed") / $duplex"
            [[ -n $partner ]] && echo "  相手ポートの最大速度: $(fmt_speed "$partner")"
        else
            echo "  状態: ケーブル未接続"
        fi

        if [[ -z $max ]]; then
            echo "  2.5Gbps: 判断できない"
        elif ((max >= 2500)); then
            echo "  2.5Gbps: 対応"
        else
            echo "  2.5Gbps: 非対応"
        fi
        echo
    done
    ((found)) || echo "有線ポートが見つからない"
}

show_nic_info() {
    local driver modes
    driver=$(ethtool -i "$IF" 2>/dev/null | awk -F': ' '$1 == "driver" { print $2 }')
    modes=$(link_modes "Supported link modes" | xargs)
    LOCAL_MAX=$(max_speed "Supported link modes")

    echo "インターフェース: $IF（ドライバ: ${driver:-不明}）"
    echo "対応リンクモード: ${modes:-読めない}"
    if [[ -z $LOCAL_MAX ]]; then
        echo "警告: 対応速度が読めない。判定はリンク速度と実測だけで行う"
    elif ((LOCAL_MAX >= 2500)); then
        echo "このPCのNICは ${LOCAL_MAX}Mbps まで対応"
    else
        echo "警告: このPCのNICは ${LOCAL_MAX}Mbps まで。2.5Gbpsの判定はできない"
    fi
}

# ---------- NetworkManagerの切り替え ----------

active_uuid() {
    nmcli -t -f UUID,DEVICE connection show --active |
        awk -F: -v d="$IF" '$2 == d { print $1; exit }'
}

setup_profile() {
    ORIG_UUID=$(active_uuid)
    if [[ -n $ORIG_UUID ]]; then
        ORIG_NAME=$(nmcli -g connection.id connection show uuid "$ORIG_UUID" 2>/dev/null)
    fi
    # 前回の計測用の接続が残って有効なままなら、元の接続は無いものとして扱う
    if [[ $ORIG_NAME == "$PROFILE_NAME" ]]; then
        ORIG_UUID=""
        ORIG_NAME=""
    fi

    # 前回強制終了したときの残りを消す
    local old
    for old in $(nmcli -t -f UUID,NAME connection show |
        awk -F: -v n="$PROFILE_NAME" '$2 == n { print $1 }'); do
        nmcli connection delete uuid "$old" >/dev/null
    done

    LCC_UUID=$(nmcli -t connection add type ethernet ifname "$IF" con-name "$PROFILE_NAME" \
        ipv4.method disabled ipv6.method link-local \
        connection.autoconnect yes connection.autoconnect-priority 999 |
        grep -oE '[0-9a-f]{8}-[0-9a-f-]{27}')
    [[ -n $LCC_UUID ]] || die "計測用の接続プロファイルを作れなかった"

    echo
    echo "計測中は $IF を計測用の接続（$PROFILE_NAME）に切り替える。"
    if [[ -n $ORIG_NAME ]]; then
        echo "元の接続: $ORIG_NAME"
        echo "スクリプトが強制終了して戻らなかったら、次を実行しろ:"
        echo "  nmcli connection delete $PROFILE_NAME; nmcli connection up \"$ORIG_NAME\""
    else
        echo "スクリプトが強制終了したら、次を実行しろ:"
        echo "  nmcli connection delete $PROFILE_NAME"
    fi
}

# 計測用の接続が有効で、リンクローカルアドレスが使える状態になるまで待つ
ensure_profile_active() {
    if [[ $(active_uuid) != "$LCC_UUID" ]]; then
        nmcli --wait 15 connection up uuid "$LCC_UUID" >/dev/null 2>&1 || return 1
    fi
    local i
    for ((i = 0; i < 10; i++)); do
        if ip -6 -o addr show dev "$IF" scope link | grep -v tentative | grep -q inet6; then
            return 0
        fi
        sleep 1
    done
    return 1
}

# ---------- LANモード ----------

# 相手へ $IF 経由で届くまで待つ。差し替え直後はDHCPなどでアドレスが付くまで時間がかかる
wait_lan_peer() {
    local i dev
    for ((i = 0; i < LAN_TIMEOUT; i++)); do
        dev=$(ip route get "$PEER" 2>/dev/null | grep -oE ' dev [^ ]+' | head -n 1 | cut -d' ' -f3)
        if [[ $dev == "$IF" ]] && ping -c 1 -W 1 -I "$IF" "$PEER" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    if [[ -n $dev && $dev != "$IF" ]]; then
        echo "相手 $PEER への通信が $dev を通る。$IF 以外（Wi-Fiなど）を切ってからやり直せ"
    else
        echo "$LAN_TIMEOUT 秒待っても相手 $PEER に届かない。$IF にIPv4アドレスが付いているか、相手が動いているか確認しろ"
    fi
    return 1
}

# ---------- iperf3の待ち受け ----------

start_server() {
    if [[ -n $(ss -ltnH "sport = :$IPERF_PORT") ]]; then
        echo "ポート $IPERF_PORT はすでに待ち受け中。既存のiperf3サーバーを使う"
        return
    fi
    (
        while :; do
            iperf3 -s -p "$IPERF_PORT" >/dev/null 2>&1
            sleep 1
        done
    ) &
    SERVER_PID=$!
}

stop_server() {
    [[ -n $SERVER_PID ]] || return
    local children
    children=$(pgrep -P "$SERVER_PID")
    kill "$SERVER_PID" 2>/dev/null
    [[ -n $children ]] && kill $children 2>/dev/null
    wait "$SERVER_PID" 2>/dev/null
    SERVER_PID=""
}

# ---------- 後片付け ----------

cleanup() {
    ((CLEANED)) && return
    CLEANED=1
    echo
    stop_server
    if [[ -n $LCC_UUID ]]; then
        nmcli connection delete uuid "$LCC_UUID" >/dev/null 2>&1
        echo "計測用の接続を削除した"
    fi
    if [[ -n $ORIG_UUID ]]; then
        if nmcli --wait 10 connection up uuid "$ORIG_UUID" >/dev/null 2>&1; then
            echo "元の接続（$ORIG_NAME）に戻した"
        else
            echo "元の接続（$ORIG_NAME）にまだ戻せない。元のネットワークのケーブルを挿してから次を実行しろ:"
            echo "  nmcli connection up \"$ORIG_NAME\""
        fi
    fi
}

# ---------- 計測 ----------

wait_carrier() {
    local i
    for ((i = 0; i < CARRIER_TIMEOUT; i++)); do
        [[ $(cat "/sys/class/net/$IF/carrier" 2>/dev/null) == 1 ]] && return 0
        sleep 1
    done
    return 1
}

own_addresses() {
    ip -6 -o addr show dev "$IF" scope link | awk '{ sub("/.*", "", $4); print $4 }'
}

# 全ノード宛てのpingで、自分以外の応答アドレスを列挙する
scan_peers() {
    local own
    own=$(own_addresses)
    ping -6 -c 2 -i 0.5 -w 3 "ff02::1%$IF" 2>/dev/null |
        grep -oE 'from fe80:[0-9a-f:]+' | awk '{ print $2 }' | sort -u |
        grep -vxF -f <(printf '%s\n' "$own")
}

# 相手を決めてPEERに入れる。前回の相手が見つかればそれを使う
find_peer() {
    local peers=() i
    for ((i = 0; i < PEER_RETRY; i++)); do
        mapfile -t peers < <(scan_peers)
        ((${#peers[@]})) && break
        sleep 1
    done
    if ((${#peers[@]} == 0)); then
        echo "相手が見つからない。相手のPCで lcc.sh が動いているか確認しろ"
        return 1
    fi

    local p
    for p in "${peers[@]}"; do
        [[ $p == "$PEER" ]] && return 0
    done

    if ((${#peers[@]} == 1)); then
        PEER=${peers[0]}
    else
        echo "複数の機器が応答した。ハブが他のネットワークに繋がっていないか確認しろ"
        local PS3="計測相手の番号: "
        select p in "${peers[@]}"; do
            [[ -n $p ]] && { PEER=$p; break; }
        done
    fi
    echo "相手: $PEER"
}

# iperf3を1方向実行してMbpsを出す。$@ はiperf3への追加引数
run_iperf() {
    local out mbps err i target="$PEER%$IF"
    ((LAN_MODE)) && target=$PEER
    for ((i = 0; i < 5; i++)); do
        out=$(timeout $((DURATION + 20)) iperf3 -c "$target" -p "$IPERF_PORT" \
            -t "$DURATION" --connect-timeout 3000 -J "$@" 2>/dev/null)
        if mbps=$(jq -er '.end.sum_received.bits_per_second / 1e6 | floor' <<<"$out" 2>/dev/null); then
            echo "$mbps"
            return 0
        fi
        err=$(jq -r '.error // empty' <<<"$out" 2>/dev/null)
        if [[ $err == *busy* ]]; then
            echo "  相手が別の計測中。3秒後にやり直す" >&2
            sleep 3
            continue
        fi
        echo "  iperf3 失敗: ${err:-応答なし（相手の lcc.sh やファイアウォールを確認しろ）}" >&2
        ((LAN_MODE)) && echo "  相手のファイアウォールで TCP $IPERF_PORT を開ける必要がある（README参照）" >&2
        return 1
    done
    return 1
}

read_counter() {
    cat "/sys/class/net/$IF/statistics/$1" 2>/dev/null || echo 0
}

# 判定文を返す。引数: リンク速度, 送信Mbps, 受信Mbps, エラー増分, 相手の最大速度
judge() {
    local speed=$1 tx=$2 rx=$3 errs=$4 partner=$5
    local result ref=$speed ref_name="リンク速度"

    # LANモードでは、経路の上限がリンク速度より低ければそちらを基準にする
    if ((LAN_MODE && PATH_MAX < speed)); then
        ref=$PATH_MAX
        ref_name="経路の上限（${PATH_MAX}Mbps）"
    fi

    if ((speed <= 0)); then
        result="リンク速度が読めない"
    elif ((speed <= 100)); then
        result="断線または2対配線のケーブル（${speed}Mbps）"
    elif [[ -z $tx || -z $rx ]]; then
        result="計測失敗"
    elif (((tx < rx ? tx : rx) * 100 < ref * OK_RATIO)); then
        result="実測が${ref_name}の${OK_RATIO}%未満。ノイズか接触不良"
    elif ((speed >= 2500)); then
        result="${speed}Mbps対応"
    elif [[ -n $LOCAL_MAX ]] && ((LOCAL_MAX < 2500)); then
        result="${speed}Mbps（このPCのNICの上限）"
    elif [[ -n $partner ]] && ((partner < 2500)); then
        result="${speed}Mbps（相手側の上限が${partner}Mbps）"
    elif [[ -n $partner && -n $LOCAL_MAX ]]; then
        result="2.5Gbps非対応。5e未満か品質不良"
    else
        result="${speed}Mbps（相手側が2.5G対応なら2.5Gbps非対応）"
    fi

    ((errs > 0)) && result+="／受信エラー${errs}件"
    echo "$result"
}

csv_field() {
    local s=${1//\"/\"\"}
    printf '"%s"' "$s"
}

result_file() {
    echo "$RESULT_DIR/lcc-$(hostname)-$(date +%Y%m%d).csv"
}

# 空欄のときに使う連番（今日のCSVの次の行番号）
next_number() {
    local file n=1
    file=$(result_file)
    [[ -f $file ]] && n=$(wc -l <"$file")
    printf 'No.%03d' "$n"
}

write_result() {
    local file
    file=$(result_file)
    mkdir -p "$RESULT_DIR"
    [[ -f $file ]] || echo "日時,ラベル,リンク速度,二重,送信Mbps,受信Mbps,エラー増分,判定" >"$file"
    local IFS=,
    echo "$*" >>"$file"
    echo "保存: $file"
}

measure() {
    local label=$1 now speed duplex partner tx="" rx="" err0 crc0 errs crcs result
    now=$(date '+%Y-%m-%d %H:%M:%S')

    echo "リンクを待つ..."
    if ! wait_carrier; then
        result="リンクしない。断線"
        echo "判定: $result"
        write_result "$now" "$(csv_field "$label")" "" "" "" "" "" "$(csv_field "$result")"
        return
    fi
    sleep 2   # オートネゴシエーション直後の値の揺れを避ける

    if ((!LAN_MODE)) && ! ensure_profile_active; then
        echo "計測用の接続を有効にできなかった"
        return
    fi

    speed=$(cat "/sys/class/net/$IF/speed" 2>/dev/null || echo -1)
    duplex=$(cat "/sys/class/net/$IF/duplex" 2>/dev/null || echo unknown)
    partner=$(max_speed "Link partner advertised link modes")
    echo "リンク速度: ${speed}Mbps / ${duplex}"
    [[ -n $partner ]] && echo "相手ポートの最大速度: ${partner}Mbps"

    local reachable=0
    if ((speed > 100)); then
        if ((LAN_MODE)); then
            wait_lan_peer && reachable=1
        else
            find_peer && reachable=1
        fi
    fi

    if ((reachable)); then
        err0=$(read_counter rx_errors)
        crc0=$(read_counter rx_crc_errors)
        echo "送信を計測中（${DURATION}秒）..."
        tx=$(run_iperf) && echo "  送信: ${tx}Mbps"
        echo "受信を計測中（${DURATION}秒）..."
        rx=$(run_iperf -R) && echo "  受信: ${rx}Mbps"
        errs=$(($(read_counter rx_errors) - err0))
        crcs=$(($(read_counter rx_crc_errors) - crc0))
        echo "受信エラー増分: ${errs}（うちCRC ${crcs}）"
    else
        errs=0
    fi

    result=$(judge "$speed" "$tx" "$rx" "$errs" "$partner")
    echo "判定: $result"
    write_result "$now" "$(csv_field "$label")" "$speed" "$duplex" "$tx" "$rx" "$errs" "$(csv_field "$result")"
}

# ---------- メイン ----------

main() {
    while getopts "t:p:m:ylh" opt; do
        case $opt in
        l) list_ports; exit 0 ;;
        t) DURATION=$OPTARG ;;
        p) LAN_MODE=1; PEER=$OPTARG ;;
        m) PATH_MAX=$OPTARG ;;
        y) ASSUME_YES=1 ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
        esac
    done
    shift $((OPTIND - 1))
    (($# == 1)) || { usage >&2; exit 1; }
    IF=$1
    [[ $DURATION =~ ^[1-9][0-9]*$ ]] || die "-t には正の整数を渡せ"
    if ((LAN_MODE)); then
        [[ $PEER =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "-p には相手のIPv4アドレスを渡せ（例: 192.168.1.50）"
        PATH_MAX=${PATH_MAX:-$LAN_PATH_MAX}
        [[ $PATH_MAX =~ ^[1-9][0-9]*$ ]] || die "-m には正の整数（Mbps）を渡せ"
    else
        [[ -z $PATH_MAX ]] || die "-m は -p と一緒に使え"
    fi

    check_commands
    check_interface
    check_network_mounts
    ((LAN_MODE)) || check_permissions
    show_nic_info

    if ((!ASSUME_YES)); then
        echo
        if ((LAN_MODE)); then
            echo "LANモード: 接続は切り替えず、ハブ経由で $PEER と計測する（経路の上限 ${PATH_MAX}Mbps）。"
        else
            echo "計測中、このPCは $IF で繋がっているネットワークから切れる。"
        fi
        read -r -p "続けるか？ [y/N] " ans
        [[ $ans == [yY] ]] || exit 0
    fi

    trap cleanup EXIT
    trap 'exit 130' INT TERM

    ((LAN_MODE)) || setup_profile
    start_server

    echo
    cat <<EOF
ケーブル（ハブ）を差し替えてから、名前を入力して Enter。q で終了。
名前は結果のCSVで見分けるための目印。自由に付けてよい。
  例: No.12（テープで番号を貼っておく）, 青-3m, 白-CAT6-1m, ハブ-BUFFALO
空欄で Enter すると連番（No.001 など）を付ける。
EOF
    local label
    while :; do
        echo
        read -r -p "名前 [空欄で $(next_number)]: " label || break
        [[ $label == q ]] && break
        [[ -n $label ]] || label=$(next_number)
        measure "$label"
    done
}

main "$@"
