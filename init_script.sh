#!/usr/bin/env bash
###ANEW:20261223a
# ============================================================
# init_script.sh — Ubuntu 目標主機的初始設定(24.04 以上)
#
# 照旁邊的 init_script.sh.conf 做:apt 更新、裝 PACKAGE 列的套件、裝開著的 SPECIAL 群組、
# 裝繁體中文語系、設定時區。可以重複執行,已經做過的部分會跳過。
#
# 用法:
#   ./init_script.sh           # 沒有參數,也沒有選單;設定都寫在 init_script.sh.conf
#   ./init_script.sh --help
#
# 建議用一般使用者執行(要能 sudo)。用 root 也能跑,但 nvm、fcitx5 的設定會寫進 /root,
# 而且 im-config 改的會是全系統的預設輸入法。
# 單一步驟失敗不會中止:最後列出失敗的項目,有任何失敗結束碼就是 1。
# 過程同時寫到 /tmp/init_script.sh.<UTC 時間>.<PID>.log。
#
# 需要:Ubuntu 24.04 以上、apt-get、dpkg;不是 root 時要有 sudo。
# 沒有 curl 也能跑(用到時會自己裝)。
# ============================================================

# 這支腳本用了 bash 才有的寫法。被 sh(dash)執行時先說清楚,不要讓它印一串語法錯誤
if [ -z "${BASH_VERSION:-}" ]; then
  echo "✗ 請用 bash 執行:bash \"$0\"" >&2
  exit 1
fi

set -uo pipefail
# 使用者的環境若匯出了 CDPATH,下面的 cd 會把目的地印出來,$(...) 就收到兩行
unset CDPATH

# 這支腳本本身是連結時(例如放在別處的捷徑),conf 仍然要到它指的那個檔案旁邊找
SELF_PATH="${BASH_SOURCE[0]}"
while [[ -L "$SELF_PATH" ]]; do
  LINK_TO=$(readlink "$SELF_PATH")
  if [[ "$LINK_TO" == /* ]]; then SELF_PATH="$LINK_TO"; else SELF_PATH="$(dirname "$SELF_PATH")/$LINK_TO"; fi
done
SCRIPT_DIR="$(cd "$(dirname "$SELF_PATH")" && pwd)"
# 上面的 cd 是照字面消掉 ..;連結寫的是相對路徑、又放在「經由另一個連結才到得了」的資料夾時,
# 照字面算出來的可能是別的資料夾。算出來的檔案和實際執行的不是同一個時,改用解開連結的路徑
[[ "$SCRIPT_DIR/${SELF_PATH##*/}" -ef "$SELF_PATH" ]] || SCRIPT_DIR="$(cd -P "$(dirname "$SELF_PATH")" && pwd)"
SCRIPT_NAME="$(basename "$SELF_PATH")"
CONF_FILE="$SCRIPT_DIR/$SCRIPT_NAME.conf"
# 提示訊息裡印的腳本名稱:照執行時的寫法,要能整行複製去執行:
# 沒有路徑(bash init_script.sh)時補上 ./;含空白時加上跳脫字元
SELF="$0"
[[ "$SELF" == */* ]] || SELF="./$SELF"
[[ "$SELF" == *[[:space:]]* ]] && printf -v SELF '%q' "$SELF"
# 檔案沒有執行權限(用 bash ~/x_script/xxx.sh 這種寫法執行)時,提示前面要加 bash 才貼得回去
[[ -x "$SELF_PATH" ]] || SELF="bash $SELF"
WORK_TMP=""   # main 才建;這次執行的暫存檔都放裡面,結束時整個刪掉

LOG_FILE=""   # main 才決定檔名;被 source 進來測函式時不建檔
FAILED=()     # 失敗的項目:最後列出來,有任何一項結束碼就是 1
SKIPPED=()    # 照規則跳過的項目(例如不是 WSL、又沒有桌面時的 GUI 程式):列出來,不算失敗
NOTES=()      # 要使用者留意的事:列出來,不算失敗
RUN_START=0   # main 開始動系統之前記下的時間(epoch 秒)
SUDO=(sudo)   # main 發現自己是 root 時改成空的

# ══ 訊息與紀錄 ═════════════════════════════════════════════

log_line() {
  local s="$*"
  [[ -n "$LOG_FILE" ]] || return 0
  # 寫進 log 的每一行都拿掉網址裡的「帳號:密碼@」(和 run 的 sed 同一個樣式):err、note 會帶著別的程式印的字,
  # 例如 apt 的錯誤行裡有整個來源網址。畫面不經過這裡,照樣印
  while [[ "$s" =~ ://[^/@[:space:]]*@ ]]; do s=${s/"${BASH_REMATCH[0]}"/://}; done
  printf '%s\n' "$s" >> "$LOG_FILE"
  return 0
}

say() {
  printf '%s\n' "$*"
  log_line "$*"
}

# 步驟的標題;log 裡多記一個 UTC 時間
step() {
  printf '\n▶ %s\n' "$*"
  log_line ""
  log_line "▶ $*  [$(date -u +%Y-%m-%dT%H:%M:%SZ)]"
}

ok() { say "   ✓ $*"; }
info() { say "   $*"; }

# 錯誤訊息走 stderr,也寫進 log
err() {
  printf '%s\n' "$*" >&2
  log_line "$*"
}

# $1 = 項目(最後的清單用它當開頭,例如 TIMEZONE、PACKAGE:vim) $2 = 原因
fail() {
  FAILED+=("$1:$2")
  err "   ✗ $1:$2"
}

skip() {
  SKIPPED+=("$1:$2")
  say "   - 跳過 $1:$2"
}

note() {
  NOTES+=("$*")
  say "   ! $*"
}

# 執行指令:輸出照常顯示,同時寫進 log。回傳的是指令本身的結束碼,不是 tee 的
run() {
  local rc
  # %q:參數裡有空白或特殊字元時,log 裡的那一行仍然可以原樣貼回去執行
  log_line "\$ $(printf '%q ' "$@")"
  if [[ -z "$LOG_FILE" ]]; then
    "$@"
    return $?
  fi
  # tee 和寫 log 的 sed 不理會 Ctrl-C 與斷線(HUP):它們和指令在同一個行程群組,會一起收到訊號。tee 先死的話,
  # 還在收尾的 apt/dpkg 下一次輸出就會因為管線斷掉而被中止,留下裝到一半的套件;log 也會少掉後半段
  # 寫進 log 的那一份拿掉網址裡的「帳號:密碼@」:apt 抓不到時會印出整個網址,log 放在大家都讀得到的 /tmp。
  # 畫面照樣由 tee 直接印(沒有換行的提示也馬上看得到);等 sed 寫完才回來,後面寫進 log 的行才不會插到前面
  "$@" 2>&1 | (
    trap '' INT HUP
    # -p:寫 log 的 sed 先結束時(/tmp 滿了、log 開不了)tee 照樣往畫面印;不加的話 tee 會因為管線斷掉跟著結束,連帶中止指令
    tee -p >(exec sed -u -E 's#://[^/@[:space:]]*@#://#g' >> "$LOG_FILE")
    wait "$!"
  )
  rc=${PIPESTATUS[0]}
  return "$rc"
}

# Ctrl-C(或 TERM、HUP)之後不能再往下做:收到時,等手上那個指令結束就停。
# apt 在安裝套件的階段會自己擋住 Ctrl-C,把手上那一批套件做完,所以可能要等一下才停
on_signal() {
  trap - INT TERM HUP
  err ""
  err "✗ 收到 $1 訊號:已中斷,後面的步驟都沒有執行"
  err "  apt 若是做到一半被打斷,依序執行 sudo dpkg --configure -a、sudo apt-get -f install(前一個印出錯誤也照做後一個),再重跑這支腳本"
  [[ -n "$LOG_FILE" ]] && err "  log:${LOG_FILE}"
  exit "$2"
}

# 暫存檔都建在這次執行專用的資料夾裡(main 建的),結束或被中斷時整個刪掉;
# 被 source 進來測函式時沒有那個資料夾,就用系統預設的位置
mktmp() {
  mktemp -p "${WORK_TMP:-${TMPDIR:-/tmp}}"
}

# root 的 PATH 可能沒有 sbin(cron、su 沒加 -l、精簡的環境):dpkg 要用的工具、locale-gen、usermod 都在那裡
ensure_sbin_path() {
  local d
  for d in /usr/local/sbin /usr/sbin /sbin; do
    [[ ":${PATH}:" == *":${d}:"* ]] || PATH="${PATH}:${d}"
  done
  export PATH
}

need() {
  local c
  local -a miss=()
  for c in "$@"; do
    command -v "$c" > /dev/null 2>&1 || miss+=("$c")
  done
  if ((${#miss[@]} > 0)); then
    err "✗ 缺少必要指令:${miss[*]}"
    return 1
  fi
}

# ══ 環境判斷 ═══════════════════════════════════════════════
# 每個判斷互不相干:容器裡可以有 systemd,WSL 也可以沒有。has_systemd、is_wsl 各只看一個固定的標記。
# 不用 systemd-detect-virt、/proc/version:在 WSL2 上的容器裡,它們都會回報成 WSL

# 沒有標記的容器(build image 的步驟、docker 以外的工具)要從 1 號行程看:它的掛載、cgroup,以及它是不是開機用的那一支。
# PID1_DIR 是給測試換成假資料夾用的
pid1_in_container() {
  local p="${PID1_DIR:-/proc/1}"
  # 只看 / 與容器工具會掛進來的三個檔:裝了 docker 的主機上,別的掛載點也有這些字
  if awk '
    $5 == "/" || $5 == "/etc/hosts" || $5 == "/etc/resolv.conf" || $5 == "/etc/hostname" {
      if ($4 ~ /docker|buildkit|containerd|kubelet|libpod|containers/ || $0 ~ /overlay.*(docker|buildkit|containerd|libpod)/) {
        found = 1
        exit
      }
    }
    END { exit !found }' "$p/mountinfo" 2> /dev/null; then
    return 0
  fi
  # cgroup v1 的機器上,路徑裡有容器工具的名字
  if grep -qE 'docker|buildkit|containerd|kubepods|lxc|libpod' "$p/cgroup" 2> /dev/null; then return 0; fi
  # 主機的 1 號行程是 systemd,或 WSL 自己的 init(沒有 systemd 的 WSL;名稱後面接著發行版的名字)。讀不到就不靠它判斷
  case "$(cat "$p/comm" 2> /dev/null)" in
    systemd | init* | openrc-init | '') return 1 ;;
  esac
  return 0
}
# 標記:docker 啟動容器時放的 /.dockerenv、podman 放的 /run/.containerenv、環境變數 container(podman、systemd-nspawn 會設)。
# 環境變數讀這個行程啟動時拿到的,不讀 shell 變數:腳本裡同名的變數(函式裡的 local 也算)會被當成它
is_container() { [[ -e /.dockerenv || -e /run/.containerenv ]] || grep -qz '^container=.' "/proc/$$/environ" 2> /dev/null || pid1_in_container; }
has_systemd() { [[ -d /run/systemd/system ]]; }
is_wsl() { [[ -e /run/WSL ]]; }
has_wayland_session() { compgen -G '/usr/share/wayland-sessions/*.desktop' > /dev/null; }
# 已經裝了桌面:X11 或 Wayland 任一種工作階段有登記(26.04 預設的 GNOME 只有 Wayland 的)
has_desktop() { compgen -G '/usr/share/xsessions/*.desktop' > /dev/null || has_wayland_session; }
# GUI 程式只在 WSL(有 WSLg)或已經裝了桌面的目標主機上安裝
gui_allowed() { is_wsl || has_desktop; }

# 這個檔是不是在 Windows 掛進 WSL 的磁碟上:看它所在的掛載點,來源是「C:\」這種磁碟代號的就是
# (WSL2 的檔案系統是 9p、WSL1 是 drvfs,來源的寫法相同)
on_windows_drive() {
  [[ "$(findmnt -n -o SOURCE -T "$1" 2> /dev/null)" == [A-Za-z]:* ]]
}

# PATH 上叫 $1 的指令在哪裡:印出路徑,找不到就什麼都不印。用 type -P:command -v 會把 shell 的函式、內建指令也算進去。
# WSL 把 Windows 的 PATH 接在後面,那裡沒有副檔名的同名腳本(例如 Windows 版 Node.js 的 npm)不是這台裝的:略過位在 Windows 磁碟的
cmd_path() {
  local p
  if ! is_wsl; then
    type -P "$1"
    return 0
  fi
  while IFS= read -r p; do
    if ! on_windows_drive "$p"; then
      printf '%s\n' "$p"
      return 0
    fi
  done < <(type -aP "$1")
  return 0
}

# 要安裝之前呼叫:PATH 上其實找得到 $1、只是被 cmd_path 略過時說一聲,免得看起來像「明明有、卻又裝一次」
note_windows_cmd() {
  local w
  w=$(type -P "$1")
  if [[ -n "$w" ]]; then info "PATH 上的 ${w} 是 Windows 那邊的,不算已安裝"; fi
  return 0
}

# $1 = /etc/os-release 的 ID $2 = VERSION_ID。只接受 24.04 以上的 Ubuntu
os_supported() {
  [[ "$1" == ubuntu && "$2" =~ ^[0-9]+\.[0-9]+$ ]] && dpkg --compare-versions "$2" ge 24.04 2> /dev/null
}

# ══ conf 解析 ══════════════════════════════════════════════
# 有效的行都以 | 開頭(前面有 # 或空白就不算);值裡的空白、tab、行尾的 \r 都去掉,所以值本身不能含空白(同 24.04 的腳本)。
# 檔案開頭的 UTF-8 BOM(Windows 的記事本會加)先拿掉,否則第一行會被當成不是 | 開頭

# 第一個 |TIMEZONE: 行的值;沒有就印空的
conf_timezone() {
  awk -F'|' 'NR == 1 { sub(/^\357\273\277/, "") }
            /^\|TIMEZONE:/ { v = $2; sub(/^TIMEZONE:/, "", v); gsub(/[ \t\r]/, "", v); print v; exit }' "$CONF_FILE"
}

# 每個 |PACKAGE: 行印一列:套件|執行檔|版本參數|版本字串要含的字。沒寫 ARG_EXE 時執行檔 = 套件名稱;沒寫 ARG_TAG 時要含的字 = 執行檔名稱。
# 同一個欄位寫了兩次(例如行尾的註解裡又寫了一次)時取第一個,同 24.04:註解不能改掉前面真正的設定
conf_packages() {
  awk 'NR == 1 { sub(/^\357\273\277/, "") }
       /^\|PACKAGE:/ {
         gsub(/[ \t\r]/, "")
         n = split($0, f, "|"); pkg = exe = ver = tag = ""; split("", seen)
         for (i = 1; i <= n; i++) {
           k = substr(f[i], 1, 8)
           if (k !~ /^(PACKAGE|ARG_EXE|ARG_VER|ARG_TAG):$/ || seen[k]++) continue
           if (k == "PACKAGE:") pkg = substr(f[i], 9)
           else if (k == "ARG_EXE:") exe = substr(f[i], 9)
           else if (k == "ARG_VER:") ver = substr(f[i], 9)
           else tag = substr(f[i], 9)
         }
         if (exe == "") exe = pkg
         if (tag == "") tag = exe
         print pkg "|" exe "|" ver "|" tag
       }' "$CONF_FILE"
}

# 開著的 SPECIAL 行(|SPECIAL: 開頭;|SPECIAL!: 是關掉的)裡的名稱,一行一個、不重複;! 開頭的名稱當成註解,不算。
# 所有開著的行合成一份清單:行只是 conf 的書寫單位(同 24.04)
conf_special() {
  awk 'NR == 1 { sub(/^\357\273\277/, "") }
       /^\|SPECIAL:/ {
         gsub(/[ \t\r]/, ""); sub(/^\|SPECIAL:/, ""); sub(/\|.*/, "")
         n = split($0, a, ",")
         for (i = 1; i <= n; i++) if (a[i] != "" && a[i] !~ /^!/ && !seen[a[i]]++) print a[i]
       }' "$CONF_FILE"
}

# conf 裡寫了卻不會被用到的行,一行印一筆「種類:行號:內容」。bad = 以 | 開頭卻不是認得的種類(內容是整行);
# field = 認得的行裡有不認得的欄位(內容是那一欄);indent = | 前面有空白,照規則被當成註解略過(內容是整行)
conf_unknown_lines() {
  awk 'NR == 1 { sub(/^\357\273\277/, "") }
       { line = $0; sub(/\r$/, "", line) }
       line ~ /^[ \t]+\|/ { sub(/^[ \t]+/, "", line); print "indent:" NR ":" line; next }
       line !~ /^\|/ { next }
       line !~ /^\|(TIMEZONE|PACKAGE|SPECIAL|SPECIAL!):/ { print "bad:" NR ":" line; next }
       {
         # 認得的行裡,後面的每一欄也要認得:欄位名稱打錯(例如 ARG_VRE)的話,那一欄會被默默略過
         t = line; gsub(/[ \t]/, "", t); n = split(t, f, "|")
         for (i = 3; i <= n; i++) {
           # END 後面的東西、# 開頭的那一欄和它之後的,是寫在行尾的註解(24.04 的 conf 可以這樣寫,不算錯)
           if (f[i] == "END" || f[i] ~ /^#/) break
           if (f[i] == "") continue
           if (f[2] ~ /^PACKAGE:/ && f[i] ~ /^(ARG_EXE|ARG_VER|ARG_TAG):/) continue
           print "field:" NR ":" f[i]
         }
       }' "$CONF_FILE"
}

# ══ 開始前的檢查(不過就結束,不動系統)══════════════════════

usage() {
  cat << EOF
用法:${SELF}
  照旁邊的 ${SCRIPT_NAME}.conf 設定這台 Ubuntu(24.04 以上):apt 更新、裝 PACKAGE 與開著的 SPECIAL 群組、
  裝繁體中文語系、設定時區。沒有參數,也沒有選單;可以重複執行。
  單一步驟失敗不會中止,最後列出失敗的項目;有任何失敗結束碼就是 1。
EOF
}

check_os() {
  local f id="" ver=""
  # /etc/os-release 不在時看 /usr/lib/os-release(前者通常只是指向後者的連結)
  for f in /etc/os-release /usr/lib/os-release; do
    [[ -r "$f" ]] || continue
    # shellcheck disable=SC1090
    id=$(. "$f" && printf '%s' "${ID-}")
    # shellcheck disable=SC1090
    ver=$(. "$f" && printf '%s' "${VERSION_ID-}")
    break
  done
  if ! os_supported "$id" "$ver"; then
    err "✗ 只支援 Ubuntu 24.04 以上;這台是 ${id:-(未知)} ${ver:-(未知)}"
    return 1
  fi
  info "OS:Ubuntu ${ver};使用者:$(id -un)"
}

# root 不用 sudo(精簡的環境可能沒裝);一般使用者要先確定拿得到 sudo,免得每一步都各失敗一次
init_sudo() {
  local root_home x
  if ((EUID == 0)); then
    SUDO=()
    # stat -L:HOME 是連結(例如 /home/u 連到別的磁碟)時,要看的是它指的那個資料夾屬於誰
    if [[ "$(stat -L -c %u "$HOME" 2> /dev/null)" != 0 ]]; then
      # sudo -E 之類:身分是 root,HOME 卻是別人的。照著寫的話,那個人的家目錄裡會多出屬於 root 的檔案,
      # 他自己之後改不動(~/.config 被這樣建出來的話,桌面程式會壞)。所以改回 root 自己的家目錄
      root_home=$(getent passwd 0 | cut -d: -f6)
      root_home=${root_home:-/root}
      if [[ -d "$HOME" ]]; then
        note "用 root 執行,而且 HOME 指向別人的家目錄(${HOME}):為了不把屬於 root 的檔案寫進去,這次改用 ${root_home}。要替那個使用者設定,請用他的身分直接執行(不要用 sudo -E)"
      else
        note "用 root 執行,而且 HOME 指向不存在的資料夾(${HOME}):這次改用 ${root_home}"
      fi
      export HOME="$root_home"
      unset XDG_CONFIG_HOME
    else
      # HOME 是 root 的,XDG_CONFIG_HOME 卻還指著別人的資料夾(例如 sudo --preserve-env、su 不加 -)時不用它:照著寫的話會在那個人的
      # 家目錄裡留下屬於 root 的檔。相對路徑照 fcitx5 的做法接在 HOME 後面再判斷;路徑裡有 .. 的一律不用(會繞過「開頭是 HOME」的比對)
      x=${XDG_CONFIG_HOME-}
      if [[ -n "$x" && "$x" != /* ]]; then x="$HOME/$x"; fi
      if [[ -n "$x" && ( "$x/" != "$HOME"/* || "$x/" == */../* ) ]]; then
        unset XDG_CONFIG_HOME
      elif [[ -n "$x" ]]; then
        # 換成接好的絕對路徑:nvm 的位置(nvm_dir 與 nvm 自己的安裝腳本)也看它,留著相對路徑的話是以執行時所在的資料夾為準,
        # 在別人的資料夾裡執行會裝出一包屬於 root 的 nvm,擁有者檢查也查不到
        export XDG_CONFIG_HOME="$x"
      fi
      note "用 root 執行:nvm、fcitx5 在 ~/.profile 與 ~/.config 的設定會寫進 ${HOME};建議改用一般使用者執行"
    fi
    return 0
  fi
  need sudo || return 1
  # 不用 sudo -v 檢查:雲主機的使用者常同時有「要密碼」和「免密碼」兩條規則,sudo -v 在這種情況仍會要密碼
  sudo -n true 2> /dev/null && return 0
  [[ -t 0 ]] && sudo true && return 0
  err "✗ 拿不到 sudo 權限(非互動環境要有免密碼的 sudo;互動環境請確認密碼)"
  return 1
}

# apt 會去抓的站,一行一個(例如 http://tw.archive.ubuntu.com);列不出來時印 http://security.ubuntu.com。
# 問 apt、不自己讀來源檔(哪些寫法算數由它決定);--print-uris 不連網、不拿鎖。經 sudo:來源檔可能只有 root 讀得到
apt_sites() {
  local out s e
  # LC_ALL=C:下面要認 apt 錯誤那一行開頭的「E: 」
  out=$("${SUDO[@]}" env LC_ALL=C apt-get update --print-uris 2>&1)
  # 網址裡的帳號密碼(http://帳號:密碼@主機)拿掉:站名會印到畫面與 log
  # 只截到第一個 / 或空白:apt 印網址時會把帳號密碼裡的 @ : 編碼,單引號卻照原樣印(密碼裡有 / 時 apt 自己就讀錯主機)
  s=$(grep -o -E "^'https?://[^/ ]+" <<< "$out" | tr -d "'" |
    sed -E 's#^(https?://)[^@/]*@#\1#' | LC_ALL=C sort -u)
  if [[ -z "$s" ]]; then
    # 來源檔有錯時 apt 一個網址都不印:先印 apt 自己的錯誤,不然只會看到後面「連不到 security.ubuntu.com」
    e=$(grep -m 1 '^E: ' <<< "$out")
    [[ -z "$e" ]] || err "   apt 列不出來源:${e#E: }"
  fi
  printf '%s\n' "${s:-http://security.ubuntu.com}"
}

# $1 = http(s)://主機[:埠],連得到就回 0。沒有 curl 時用 bash 自己開一條 TCP 連線試
site_reachable() {
  local host port
  if command -v curl > /dev/null 2>&1; then
    curl -s --connect-timeout 10 --max-time 15 -o /dev/null "$1"
    return
  fi
  host=${1#*://}
  if [[ "$host" == *:* ]]; then
    port=${host##*:}
    host=${host%%:*}
  elif [[ "$1" == https://* ]]; then
    port=443
  else
    port=80
  fi
  # shellcheck disable=SC2016  # 主機與埠號用位置參數傳進去,不拼進指令字串:網址是從來源檔讀來的
  timeout 15 bash -c 'exec 3<> "/dev/tcp/$1/$2"' _ "$host" "$port" 2> /dev/null
}

# apt 會去抓的站一個都連不到才停;只有部分連不到就提醒一行,照常往下做(抓不到的由 apt_update 回報)。
# 連不到的再試兩次,免得一時不通就被當成連不到。每一輪把還沒連到的站同時試:等多久不跟著站數變長
check_network() {
  local site good="" bad="" i n
  local -a left=() sites=() pids=()
  mapfile -t left < <(apt_sites)
  for n in 1 2 3; do
    if ((n > 1)); then
      info "網路:連不到 ${bad#、},再試一次(第 ${n} 次)"
      # 重試之前等一下:馬上失敗的站(拒絕連線、名稱還查不到)連著試,等於只試一次
      sleep 2
    fi
    sites=("${left[@]}") pids=() left=() bad=""
    for site in "${sites[@]}"; do
      site_reachable "$site" &
      pids+=("$!")
    done
    for i in "${!pids[@]}"; do
      if wait "${pids[i]}"; then
        good+="、${sites[i]}"
      else
        left+=("${sites[i]}")
        bad+="、${sites[i]}"
      fi
    done
    [[ -n "$bad" ]] || break
  done
  if [[ -z "$good" ]]; then
    err "✗ 連不到 ${bad#、}:請確認這台機器連得上網路再執行"
    return 1
  fi
  [[ -z "$bad" ]] || note "連不到 ${bad#、}(試了 3 次):這次拿不到它提供的套件與更新,其餘照常做"
  info "網路:連得到 ${good#、}"
}

# ══ 各步驟 ═════════════════════════════════════════════════

# apt 的鎖被別的程式拿著時最多等這麼久(秒)。剛開機的雲主機常有 unattended-upgrades 在背景跑,
# 不等的話每一個 apt 步驟都會馬上失敗
APT_LOCK_WAIT=600
APT_STOPPED_TOLD=""   # 停住的 apt 只說明一次

# 有沒有停住(狀態 T)、又拿著鎖(/proc/locks 裡有它)的 apt-get、apt、dpkg:停住的不會自己結束,鎖也不放,apt 的步驟等多久都拿不到。
# 沒拿鎖的(例如別的終端機按 Ctrl-Z 停住的 apt list | less)不擋 apt 的步驟
# 有的話第一次說明怎麼收拾,回傳 0;沒有(或沒有 ps 可用)回傳 1
apt_stopped() {
  local pid="" comm=""
  read -r pid comm < <(ps -C apt-get,apt,dpkg -o pid=,stat=,comm= 2> /dev/null | awk 'NR == FNR { if ($2 != "->") held[$5] = 1; next } $2 ~ /^T/ && ($1 in held) { print $1, $3; exit }' /proc/locks - 2> /dev/null)
  [[ -n "$pid" ]] || return 1
  if [[ -z "$APT_STOPPED_TOLD" ]]; then
    APT_STOPPED_TOLD=yes
    err "   ✗ ${comm}(PID ${pid})停住了,不會自己結束,它拿著的 apt 鎖也不放:這次 apt 的步驟都先不做"
    err "     26.04 上用 sudo 執行、輸出接到管線(例如 | tee)的 apt 在 ssh 斷線時會這樣停住。請執行"
    err "     sudo kill -TERM ${pid}; sudo kill -CONT ${pid},等 ps -C dpkg 列不出東西,再依序執行 sudo dpkg --configure -a、sudo apt-get -f install,之後重新執行"
    err "     (是在別的終端機按 Ctrl-Z 暫停的,回到那個終端機執行 fg 讓它做完就好)"
  fi
  return 0
}

apt_get() {
  # 套件更新遇到「這台的設定檔被改過」一律保留現有的那一份,不讓 dpkg 停下來問:沒有終端機時問不到就失敗,套件卡在裝到一半;
  # 有終端機時也回答不了(apt 的輸出經過 tee 寫進 log,sudo 這時不會把鍵盤輸入轉給指令),連 Ctrl-C 也停不下來
  local -a opts=(-o "DPkg::Lock::Timeout=${APT_LOCK_WAIT}"
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
  # 停住的 apt 拿著鎖不放:不等鎖等到逾時(每一步十分鐘),直接失敗
  apt_stopped && return 1
  # 鍵盤輸入不接終端機:26.04 的 sudo(sudo-rs)替指令另開一個終端機,ssh 斷線之後把指令留在那裡的背景,
  # apt 結束前動到終端機就被停住,拿著 dpkg 的鎖一直不結束
  run "${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get "${opts[@]}" "$@" < /dev/null
}

# 印出這次執行期間 /etc 底下新產生的 .dpkg-dist、.ucf-dist(套件帶了新版設定檔、這台的那個檔被改過,所以保留現有的),一行一個。
# $1 = 開始的時間(epoch 秒)。比的是 ctime:dpkg 解出來的檔,mtime 是套件打包的時間,不是現在
kept_conffiles() {
  "${SUDO[@]}" find /etc \( -name '*.dpkg-dist' -o -name '*.ucf-dist' \) -newerct "@$1" 2> /dev/null | sort
}

note_kept_conffiles() {
  local f
  while IFS= read -r f; do
    note "套件帶了新版設定檔,這台改過所以保留原本的,新版在:${f}"
  done < <(kept_conffiles "$RUN_START")
  return 0
}

# apt 剛才的失敗是不是因為「鎖被別的程式拿著」:看它最後印的那幾行裡不跟著語系變的部分(E: 開頭、有那兩把鎖的路徑)。
# 鎖檔本身打不開時 apt 也會印出路徑,那種等再久也沒用:訊息結尾是錯誤碼 11(暫時拿不到)的才算被拿著
apt_lock_held() {
  tail -n 5 "$LOG_FILE" | awk '
    /^E:/ && (/\/var\/lib\/apt\/lists\/lock/ || /\/var\/cache\/apt\/archives\/lock/) &&
      (!/ - open \(/ || / - open \(11:/) { held = 1 }
    END { exit !held }'
}

# apt-get update、clean、autoclean 用的是另外兩把鎖(套件清單的、下載暫存區的),上面那個選項管不到,所以自己等
apt_wait() {
  local waited=0
  while :; do
    apt_get "$@" && return 0
    if ((waited >= APT_LOCK_WAIT)) || [[ -z "$LOG_FILE" ]] || ! apt_lock_held; then
      return 1
    fi
    info "apt 正被別的程式鎖住,等 10 秒再試(已經等了 ${waited} 秒)"
    sleep 10
    waited=$((waited + 10))
  done
}

# 有來源抓不到時要回非零:照預設 apt 只印警告、回 0,看不出這次少了更新。每條連線最多等 10 秒
apt_update() {
  apt_wait -o APT::Update::Error-Mode=any -o Acquire::http::Timeout=10 -y update
}

apt_update_upgrade() {
  step "apt update / upgrade"
  apt_update || fail "apt:update" "apt-get update 失敗(原因在上面 apt 的訊息裡)"
  apt_get -y upgrade || fail "apt:upgrade" "apt-get upgrade 失敗(原因在上面 apt 的訊息裡)"
}

apt_cleanup() {
  step "apt full-upgrade / autoremove / clean"
  apt_get -y full-upgrade || fail "apt:full-upgrade" "apt-get full-upgrade 失敗(原因在上面 apt 的訊息裡)"
  apt_get -y autoremove || fail "apt:autoremove" "apt-get autoremove 失敗(原因在上面 apt 的訊息裡)"
  apt_wait -y autoclean || fail "apt:autoclean" "apt-get autoclean 失敗(原因在上面 apt 的訊息裡)"
  apt_wait clean || fail "apt:clean" "apt-get clean 失敗(原因在上面 apt 的訊息裡)"
}

# 開機至今的秒數(整數),用來量「過了多久」。不用 SECONDS:它跟著系統時鐘走,
# 時鐘正在被校正時(WSL、VM 常見)量出來的時間不準
uptime_s() {
  local up
  if read -r up _ 2> /dev/null < /proc/uptime; then
    printf '%s\n' "${up%%.*}"
  else
    printf '%s\n' "$SECONDS"
  fi
}

# conf 寫的套件沒有裝、指令卻屬於另一個 apt 套件時提醒一行:apt 找不到那個套件時(例如它的套件站不通),會改裝提供同一個名字的別的套件。
# $1 = 套件 $2 = 執行檔 $3 = 指令所屬的套件(exe_owner 印的;不是 apt 裝的就是空的) $4 = new 表示是這次才裝的
note_other_owner() {
  local cand
  [[ -n "$3" && "$3" != "$1" ]] || return 0
  pkg_installed "$1" && return 0
  if [[ "${4-}" == new ]]; then
    note "apt 這次裝上的是 $3,不是 conf 寫的 $1"
    return 0
  fi
  # 套件庫裡有這個名字的真套件才提醒:conf 寫別名(例如 awk,真正的套件是 mawk)是可以的。LC_ALL=C、經 sudo 的理由同 install_vendor_package
  cand=$("${SUDO[@]}" env LC_ALL=C apt-cache policy "$1" 2> /dev/null | awk '/Candidate:/ { print $2 }')
  [[ -n "$cand" && "$cand" != "(none)" ]] || return 0
  # 只給模擬的指令,不替使用者預測 apt 會怎麼做:conf 的套件可能是過渡套件、metapackage,也可能和 $3 互相衝突
  # (26.04 的 coreutils-from-gnu:apt 拒絕;自己移除 $3 又會連帶移除 build-essential)。-s 不用 sudo,會怎樣由 apt 自己列出
  note "指令 $2 來自套件 $3,conf 寫的 $1 沒有裝:要裝的話先執行 apt-get install -s $1,看 apt 會不會拒絕、要移除哪些套件,沒問題再拿掉 -s、加 sudo 執行"
}

# 執行檔已經在 PATH 上就不裝(同 24.04:別的方式裝的也算);裝完用版本參數跑一次,確認它真的能用。
# $1 = 套件 $2 = 執行檔 $3 = 版本參數(可以是空的) $4 = 版本字串要含的字
install_package() {
  local pkg="$1" exe="$2" ver="$3" tag="$4" path owner out line rc vout t0
  step "PACKAGE ${pkg}"
  # 名稱照 Debian 套件的規則;擋掉 conf 打錯的字,也免得開頭的 - 被 apt-get 當成選項
  if [[ ! "$pkg" =~ ^[a-z0-9][a-z0-9+.-]*$ ]]; then
    fail "PACKAGE:${pkg}" "套件名稱不合法(只能有小寫英數字與 + . -),conf 寫錯了?"
    return 1
  fi
  path=$(cmd_path "$exe")
  if [[ -n "$path" ]]; then
    ok "已安裝(${path})"
    owner=$(exe_owner "$path")
    keep_packages "$pkg" "$owner"
    note_other_owner "$pkg" "$exe" "$owner"
  elif [[ "$exe" == "$pkg" ]] && pkg_installed "$pkg"; then
    # 沒有同名指令的套件(字型、函式庫之類):看套件有沒有裝,不做版本檢查。
    # 但 conf 寫了版本參數就表示它應該有指令:多半是漏了 ARG_EXE,不能當成沒事
    if [[ -n "$ver" ]]; then
      fail "PACKAGE:${pkg}" "套件裝了,但 PATH 上沒有叫 ${exe} 的指令,版本檢查做不了:指令若是別的名字請加 ARG_EXE,沒有指令的套件請拿掉 ARG_VER"
      return 1
    fi
    ok "已安裝(套件 ${pkg};沒有同名的指令)"
    keep_packages "$pkg"
    return 0
  else
    note_windows_cmd "$exe"
    if ! apt_get -y install "$pkg"; then
      fail "PACKAGE:${pkg}" "apt-get install ${pkg} 失敗(原因在上面 apt 的訊息裡)"
      return 1
    fi
    path=$(cmd_path "$exe")
    if [[ -z "$path" ]]; then
      if [[ "$exe" == "$pkg" && -z "$ver" ]] && pkg_installed "$pkg"; then
        ok "已安裝 ${pkg}(沒有同名的指令,不做版本檢查)"
        return 0
      fi
      fail "PACKAGE:${pkg}" "裝完還是找不到指令 ${exe}:指令若是別的名字請加(或改)ARG_EXE,沒有指令的套件請拿掉 ARG_VER"
      return 1
    fi
    ok "已安裝 ${pkg}"
    note_other_owner "$pkg" "$exe" "$(exe_owner "$path")" new
  fi
  # 沒寫版本參數就不執行:不帶參數直接跑,有些程式會停在那裡等輸入
  [[ -n "$ver" ]] || return 0
  # 最多等 20 秒,不理 TERM 的再過 5 秒強制結束。輸出先寫到暫存檔、不直接用 $(...) 收:
  # 指令留下的背景行程若抓著輸出不放,$(...) 會一直等到它結束
  vout=$(mktmp) || {
    fail "PACKAGE:${pkg}" "建不出暫存檔"
    return 1
  }
  t0=$(uptime_s)
  # setsid:不給它終端機。會去讀終端機的指令(例如要 sudo 密碼的包裝腳本)在 26.04 的 timeout 底下會被停住,
  # 20 秒也不會到期,整個執行卡住;沒有終端機時它開不了 /dev/tty,直接失敗
  setsid -w timeout -k 5 20 "$path" "$ver" > "$vout" 2>&1 < /dev/null
  rc=$?
  out=$(head -c 65536 "$vout")
  rm -f "$vout"
  # 124、137 是 timeout 停掉它時的結束碼;指令自己也可能回這兩個數字,所以還要看是不是真的過了那麼久
  if ((rc == 124 || rc == 137)) && (($(uptime_s) - t0 >= 19)); then
    fail "PACKAGE:${pkg}" "「${exe} ${ver}」超過 20 秒沒有結束,已經強制停止(conf 的 ARG_VER 寫對了嗎?)"
    return 1
  fi
  line=$(grep -i -m 1 -F -e "$pkg" -e "$tag" <<< "$out")
  if [[ -z "$line" ]]; then
    line=$(grep -m 1 . <<< "$out")
    fail "PACKAGE:${pkg}" "「${exe} ${ver}」的輸出裡找不到 ${pkg} 或 ${tag}(指令不能用,或 conf 的 ARG_VER、ARG_TAG 要調整);它印的第一行是:${line:-(沒有輸出)}"
    return 1
  fi
  info "版本:${line}"
}

install_packages() {
  local row pkg exe ver tag
  local -a rows=()
  # 先全部讀進陣列再跑:迴圈裡的 apt-get、sudo 會讀 stdin,邊讀邊跑的話剩下的行會被它們讀走
  mapfile -t rows < <(conf_packages)
  ((${#rows[@]} > 0)) || return 0
  for row in "${rows[@]}"; do
    IFS='|' read -r pkg exe ver tag <<< "$row"
    install_package "$pkg" "$exe" "$ver" "$tag"
  done
  return 0
}

SPECIAL_KNOWN=(xfce4 fcitx5 fcitx5-cangjie google-chrome microsoft-edge nodejs npm nvm vscode)
SPECIAL_ON=()   # conf 裡開著、而且認得的名稱

# conf 寫了不認得的名稱(多半是打錯字)要讓人知道:記成失敗,不是默默略過
load_special() {
  local n
  SPECIAL_ON=()
  while IFS= read -r n; do
    if [[ " ${SPECIAL_KNOWN[*]} " == *" $n "* ]]; then
      SPECIAL_ON+=("$n")
    else
      fail "SPECIAL:${n}" "不認得的名稱(可用:${SPECIAL_KNOWN[*]})"
    fi
  done < <(conf_special)
  return 0
}

special_on() {
  [[ " ${SPECIAL_ON[*]-} " == *" $1 "* ]]
}

# 寫了卻不會生效的行要讓人知道:打錯字的記成失敗,| 前面有空白的提醒一下
check_conf_lines() {
  local row kind n text
  while IFS= read -r row; do
    # 自己拆,不用 IFS=: read:那樣會吃掉內容結尾的冒號
    kind=${row%%:*}
    row=${row#*:}
    n=${row%%:*}
    text=${row#*:}
    case "$kind" in
      bad) fail "conf:第 ${n} 行" "不認得的設定(打錯字?),沒有生效:${text}" ;;
      field) fail "conf:第 ${n} 行" "不認得的欄位(打錯字?),這一欄沒有生效:${text}" ;;
      *) note "conf 第 ${n} 行的 | 前面有空白,被當成註解略過:${text}" ;;
    esac
  done < <(conf_unknown_lines)
  return 0
}

# $1 = 失敗時的項目名稱 $2 = 用來判斷裝了沒的執行檔,其餘 = 要裝的套件
# 執行檔已經在 PATH 上就不裝(同 24.04:別的方式裝的也算,例如 devcontainer feature 裝的 node)
apt_install_for() {
  local item="$1" exe="$2" path
  shift 2
  path=$(cmd_path "$exe")
  if [[ -n "$path" ]]; then
    ok "${exe} 已安裝(${path})"
    keep_packages "$@" "$(exe_owner "$path")"
    return 0
  fi
  note_windows_cmd "$exe"
  if ! apt_get -y install "$@"; then
    fail "$item" "apt-get install $* 失敗(原因在上面 apt 的訊息裡)"
    return 1
  fi
  if [[ -z "$(cmd_path "$exe")" ]]; then
    fail "$item" "裝完還是找不到指令 ${exe}"
    return 1
  fi
  ok "已安裝 $*"
}

pkg_installed() {
  [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2> /dev/null)" == installed ]]
}

# 使用者用 apt-mark hold 保住的套件
pkg_held() {
  [[ "$(dpkg-query -W -f='${db:Status-Want}' "$1" 2> /dev/null)" == hold ]]
}

# $1 = 執行檔的路徑。印出它所屬的 apt 套件名稱;不是 apt 裝的就印空的。
# conf 寫的可能是別名(例如 24.04 的 dnsutils,真正的套件是 bind9-dnsutils),要保住的是真正的那一個
exe_owner() {
  local p q alt out
  # 先用原本的路徑問:/usr/bin/python3 屬於 python3-minimal,解開連結後問到的會是帶版本號的 python3.X-minimal,
  # 把它標成手動安裝的話,以後換了版本舊的那個就一直留著。原本的路徑沒人認(alternatives 的連結)才解開連結再問
  for p in "$1" "$(readlink -f "$1" 2> /dev/null)"; do
    [[ -n "$p" ]] || continue
    # 24.04 的 dpkg 把不少檔案記在 /bin、/sbin 底下(實際的位置是 /usr/bin、/usr/sbin),兩種寫法都問。
    # 反過來也要:PATH 把 /bin 排在 /usr/bin 前面時,找到的是 /bin/… 的寫法
    case "$p" in
      /bin/* | /sbin/*) alt="/usr$p" ;;
      /usr/bin/* | /usr/sbin/*) alt="${p#/usr}" ;;
      *) alt="" ;;
    esac
    for q in "$p" "$alt"; do
      [[ -n "$q" ]] || continue
      # diversion 那幾行不是「誰的檔」
      out=$(LC_ALL=C dpkg-query -S "$q" 2> /dev/null | grep -v -e '^diversion ' -e '^local diversion ' | head -n 1)
      if [[ -n "$out" ]]; then
        out=${out%%:*}
        printf '%s\n' "${out%%,*}"
        return 0
      fi
    done
  done
}

# conf 要的套件若是當初被別的套件順便帶進來的(apt 記成「自動安裝」),改標成手動安裝:
# 不然結尾的 autoremove 可能把它當成沒人要的東西移除,而這一次執行還回報成功
keep_packages() {
  local p
  for p in "$@"; do
    [[ -n "$p" ]] || continue
    [[ -n "$(apt-mark showauto "$p" 2> /dev/null)" ]] || continue
    run "${SUDO[@]}" apt-mark manual "$p" > /dev/null ||
      note "沒能把 ${p} 標成手動安裝(sudo apt-mark manual ${p}),它之後可能被 autoremove 移除"
  done
}

# ── nodejs、npm、nvm ──────────────────────────────────────

# nvm 的位置,照 nvm 安裝腳本自己的預設順序:NVM_DIR、$XDG_CONFIG_HOME/nvm、~/.nvm
nvm_dir() {
  local d
  if [[ -n "${NVM_DIR-}" ]]; then
    printf '%s\n' "$NVM_DIR"
    return 0
  fi
  if [[ -n "${XDG_CONFIG_HOME-}" ]]; then d="$XDG_CONFIG_HOME/nvm"; else d="$HOME/.nvm"; fi
  # 算出來的位置還沒有 nvm、而 ~/.nvm 已經有一份時,用 ~/.nvm:
  # 不然會在別處再裝一份,使用者的 shell 讀的卻還是舊的那一份
  if [[ ! -s "$d/nvm.sh" && -s "$HOME/.nvm/nvm.sh" ]]; then d="$HOME/.nvm"; fi
  printf '%s\n' "$d"
}

# $1 = nvm 的位置。印出已安裝的版號(例如 0.40.3),沒裝就印空的。nvm 是 shell 函式,要把 nvm.sh 讀進來才問得到:放在子 shell 裡
# 並關掉 set -u(nvm.sh 不是照 set -u 寫的);--no-use 是只載入、不切換 node 版本(沒有預設版本時那一步會回報失敗)
nvm_installed_version() {
  [[ -s "$1/nvm.sh" ]] || return 0
  (
    set +u
    # shellcheck disable=SC1091
    . "$1/nvm.sh" --no-use > /dev/null 2>&1
    nvm --version 2> /dev/null
  ) || true
}

# 每次執行都對齊最新的正式版:沒裝就裝,舊版就更新(24.04 的腳本寫死 v0.39.1)。
# 連不到 GitHub 時這一項記成失敗,腳本其餘部分照常
install_nvm() {
  local dir url latest cur tmp rc probe owner
  step "SPECIAL nvm"
  apt_install_for "SPECIAL:nvm" curl curl ca-certificates || return 1
  dir=$(nvm_dir)
  # 最新版號:看 releases/latest 轉到哪個 tag。不用 GitHub API(沒登入時每小時只能問 60 次)
  url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --connect-timeout 10 --max-time 30 \
    https://github.com/nvm-sh/nvm/releases/latest 2> /dev/null)
  latest="${url##*/}"
  if [[ ! "$latest" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    fail "SPECIAL:nvm" "取不到 nvm 的最新版號(連不到 github.com?),這次沒有安裝或更新 nvm"
    return 1
  fi
  cur=$(nvm_installed_version "$dir")
  if [[ "v${cur}" == "$latest" ]]; then
    ok "nvm 已是最新版 ${latest}(${dir})"
    return 0
  fi
  # 用 root 執行、而 nvm 的位置(或它上層已經存在的資料夾)屬於別的使用者時不裝(sudo -E、不加 - 的 su、devcontainer 的 NVM_DIR 都會這樣):
  # 裝下去的檔案會屬於 root,那個使用者之後不能再用 nvm 裝 node,也更新不了 nvm
  if ((EUID == 0)); then
    probe="$dir"
    while [[ ! -e "$probe" && "$probe" == */* && "$probe" != / ]]; do probe=$(dirname "$probe"); done
    owner=$(stat -L -c %U "$probe" 2> /dev/null)
    if [[ -n "$owner" && "$owner" != root ]]; then
      skip "SPECIAL:nvm" "${dir} 屬於 ${owner},用 root 安裝會讓 ${owner} 之後不能用 nvm:請改用 ${owner} 的身分執行這支腳本"
      return 0
    fi
  fi
  info "nvm:${cur:+v${cur} → }${latest}(位置:${dir})"
  tmp=$(mktmp) || {
    fail "SPECIAL:nvm" "建不出暫存檔"
    return 1
  }
  # 先整份下載完再執行:邊下載邊交給 bash 的話,斷線時會執行到半份腳本
  if ! curl -fsSL --connect-timeout 10 --max-time 120 -o "$tmp" \
    "https://raw.githubusercontent.com/nvm-sh/nvm/${latest}/install.sh"; then
    rm -f "$tmp"
    fail "SPECIAL:nvm" "下載 nvm ${latest} 的安裝腳本失敗,這次沒有安裝或更新 nvm"
    return 1
  fi
  # 位置已經存在時明講給安裝腳本;還不存在時讓它用自己的預設(它不接受指到不存在的資料夾)
  if [[ -d "$dir" ]]; then run env NVM_DIR="$dir" bash "$tmp"; else run bash "$tmp"; fi
  rc=$?
  rm -f "$tmp"
  cur=$(nvm_installed_version "$dir")
  if ((rc != 0)) || [[ "v${cur}" != "$latest" ]]; then
    fail "SPECIAL:nvm" "nvm 的安裝腳本沒有成功(結束碼 ${rc};目前的版本:${cur:-沒有})"
    return 1
  fi
  ok "nvm ${latest}(重新登入,或執行 . \"${dir}/nvm.sh\" 之後可用)"
}

# nvm 管理的 node(版本最大的那一個)的路徑;沒有就印空的。那個資料夾要真的是 nvm(有 nvm.sh)、node 那個檔有執行權限才算。
# 不實際執行它來確認:那會是用現在的身分去跑別人放的檔
nvm_node_path() {
  local dir
  dir=$(nvm_dir)
  [[ -s "$dir/nvm.sh" ]] || return 0
  compgen -G "$dir/versions/node/*/bin/node" | sort -V | while IFS= read -r p; do
    [[ -x "$p" ]] && printf '%s\n' "$p"
  done | tail -n 1
}

install_nodejs_group() {
  local n nvm_node
  if ! special_on nodejs; then
    for n in npm nvm; do
      if special_on "$n"; then
        step "SPECIAL ${n}"
        skip "SPECIAL:${n}" "conf 沒有開 nodejs(${n} 要和 nodejs 一起開)"
      fi
    done
    return 0
  fi
  step "SPECIAL nodejs"
  # nvm 裝的 node 只有載入過 nvm 的 shell 才在 PATH 上,這支腳本看不到;所以另外看 nvm 的資料夾,
  # 免得已經用 nvm 管 node 的機器又被裝一份 apt 的 nodejs
  nvm_node=""
  if [[ -z "$(cmd_path node)" ]]; then nvm_node=$(nvm_node_path); fi
  if [[ -n "$nvm_node" ]]; then
    ok "node 已安裝(由 nvm 管理:${nvm_node})"
  else
    apt_install_for "SPECIAL:nodejs" node nodejs && info "node $(node --version 2>&1)"
  fi
  if special_on npm; then
    step "SPECIAL npm"
    if [[ -n "$nvm_node" && -e "${nvm_node%/node}/npm" ]]; then
      ok "npm 已安裝(由 nvm 管理:${nvm_node%/node}/npm)"
    elif [[ -n "$nvm_node" ]]; then
      # 用 apt 裝 npm 會連 apt 的 nodejs 一起裝進來,和 nvm 的 node 變成兩套
      skip "SPECIAL:npm" "node 是 nvm 管理的,但它旁邊沒有 npm(${nvm_node%/node}/npm):請用 nvm 重裝那一版 node,不用 apt 另外裝 npm"
    else
      apt_install_for "SPECIAL:npm" npm npm && info "npm $(npm --version 2>&1)"
    fi
  fi
  if special_on nvm; then install_nvm; fi
  return 0
}

# ── GUI 程式:xfce4、fcitx5、fcitx5-cangjie、google-chrome、microsoft-edge、vscode ──

# 從 stdin 讀名稱(一行一個),印成一行、用空白隔開;超過 5 個只列前 5 個,後面寫總數
short_list() {
  awk 'NF { n++; if (n <= 5) s = s (n > 1 ? " " : "") $1 } END { if (n > 5) s = s " 等 " n " 個套件"; printf "%s", s }'
}

# WSL 上移除已經裝著的 xfce4-notifyd(新安裝時在 install_xfce4 裡就不裝):WSLg 上它起不來,有程式發桌面通知時只會跳出錯誤框。
# 先用 apt-get -s 模擬:移除它會連帶動到別的套件時不移除,只提醒
remove_wsl_notifyd() {
  local sim removes installs msg
  if ! is_wsl || ! pkg_installed xfce4-notifyd; then return 0; fi
  # 使用者用 apt-mark hold 保住它:照他的設定不移除(不然 apt 每次都拒絕,每次執行都記一個失敗)
  if pkg_held xfce4-notifyd; then
    note "沒有移除 xfce4-notifyd(WSLg 上它起不來,有程式發通知時會跳錯誤框):它被 hold 住了。要移除請先執行 sudo apt-mark unhold xfce4-notifyd"
    return 0
  fi
  # 模擬本身失敗(例如需要它的套件被 hold 住)時看不出會動到什麼:不移除,只提醒,帶出 apt 的第一行錯誤
  if ! sim=$("${SUDO[@]}" env LC_ALL=C apt-get -s remove xfce4-notifyd 2>&1); then
    msg=$(grep -m 1 '^E:' <<< "$sim")
    note "沒有移除 xfce4-notifyd(WSLg 上它起不來,有程式發通知時會跳錯誤框):apt 模擬移除時失敗(${msg:-看不出原因})。要移除請自己執行 sudo apt-get remove xfce4-notifyd,看清楚 apt 列出的變動再決定"
    return 0
  fi
  removes=$(awk '$1 == "Remv" && $2 != "xfce4-notifyd" { print $2 }' <<< "$sim" | short_list)
  installs=$(awk '$1 == "Inst" { print $2 }' <<< "$sim" | short_list)
  if [[ -n "$removes$installs" ]]; then
    msg="沒有移除 xfce4-notifyd(WSLg 上它起不來,有程式發通知時會跳錯誤框):移除它的話 apt 會"
    if [[ -n "$removes" ]]; then msg+="連帶移除 ${removes}"; fi
    if [[ -n "$removes" && -n "$installs" ]]; then msg+=",並"; fi
    if [[ -n "$installs" ]]; then msg+="另外安裝 ${installs}"; fi
    note "${msg}。要移除請自己執行 sudo apt-get remove xfce4-notifyd,看清楚 apt 列出的變動再決定"
    return 0
  fi
  if apt_get -y remove xfce4-notifyd; then
    ok "已移除 xfce4-notifyd(WSLg 上它起不來,有程式發通知時只會跳錯誤框)"
  else
    fail "SPECIAL:xfce4" "移除不了 xfce4-notifyd(原因在上面 apt 的訊息裡):WSLg 上它起不來,有程式發通知時會跳錯誤框"
  fi
}

install_xfce4() {
  local -a pkgs=(xfce4)
  local had_notifyd=0
  step "SPECIAL xfce4"
  if [[ -e /usr/bin/xfce4-about ]]; then
    ok "xfce4 已安裝"
    keep_packages xfce4
    remove_wsl_notifyd
    return 0
  fi
  # 套件名稱後面加 -:要 apt 不裝那個套件。已經裝著的(別的套件帶進來的)不加:那樣 apt 會不經模擬,就把它和需要它的套件
  # 一起移除;裝完再交給 remove_wsl_notifyd,和重跑時一樣先模擬
  if is_wsl; then
    if pkg_installed xfce4-notifyd; then had_notifyd=1; else pkgs+=(xfce4-notifyd-); fi
  fi
  # 明確要 Recommends:Xorg 是靠 xfce4 的 Recommends 帶進來的,這台若設成預設不裝 Recommends 就會少掉
  if ! apt_get -y --install-recommends install "${pkgs[@]}"; then
    fail "SPECIAL:xfce4" "apt-get install xfce4 失敗(原因在上面 apt 的訊息裡)"
    return 1
  fi
  # 同 24.04:讓不是在本機主控台登入的使用者也能啟動 X(startxfce4)。
  # 這個檔是 xserver-xorg-legacy 安裝時產生的,沒有就不用改
  if [[ -f /etc/X11/Xwrapper.config ]]; then
    run "${SUDO[@]}" sed -i 's/allowed_users=console/allowed_users=anybody/g' /etc/X11/Xwrapper.config ||
      fail "SPECIAL:xfce4" "改不了 /etc/X11/Xwrapper.config"
    info "/etc/X11/Xwrapper.config:$(grep -v '^#' /etc/X11/Xwrapper.config | tr '\n' ' ')"
  else
    info "沒有 /etc/X11/Xwrapper.config,略過 allowed_users 的設定"
  fi
  ok "已安裝 xfce4(X11 版)"
  # apt 只會印英文的「not installed, so not removed」,這裡說明是刻意的
  if ((had_notifyd)); then
    remove_wsl_notifyd
  elif is_wsl; then
    info "WSL 上刻意不裝 xfce4 的通知程式 xfce4-notifyd(WSLg 上它起不來,有程式發通知時只會跳錯誤框)"
  fi
}

FCITX_BEGIN='# >>> init_script.sh fcitx5 >>>'
FCITX_END='# <<< init_script.sh fcitx5 <<<'

# WSL:把 fcitx5 的環境變數與啟動指令寫進 ~/.profile,用固定的開始、結束標記包起來;重跑時原地換掉那一段,不會越寫越多。
# 回傳 2 = 標記被改壞了(不成對、重複、順序顛倒),沒有動檔案
write_profile_fcitx5() {
  local f="$HOME/.profile" tmp blk nb=0 ne=0 lb=0 le=0 rc
  # 檔案在、卻讀不到(例如權限只剩可寫):不能當成空的來處理,那樣原本的內容會整個被換掉
  if [[ -e "$f" && ! -r "$f" ]]; then return 3; fi
  if [[ -f "$f" ]]; then
    nb=$(grep -c -x -F -- "$FCITX_BEGIN" "$f")
    ne=$(grep -c -x -F -- "$FCITX_END" "$f")
    lb=$(grep -n -x -F -m 1 -- "$FCITX_BEGIN" "$f" | cut -d: -f1)
    le=$(grep -n -x -F -m 1 -- "$FCITX_END" "$f" | cut -d: -f1)
  fi
  # 標記要嘛都沒有,要嘛剛好一組、而且開始在結束前面。不是這樣(被手動改過)就不動它:
  # 照著刪會刪到使用者自己的內容
  if ((nb != ne || nb > 1)) || ((nb == 1 && ${lb:-0} > ${le:-0})); then
    return 2
  fi
  tmp=$(mktmp) || return 1
  blk=$(mktmp) || {
    rm -f "$tmp"
    return 1
  }
  {
    printf '%s\n' "$FCITX_BEGIN"
    cat << 'EOF'
# 這一段由 init_script.sh 寫入,每次執行都會重寫;要調整請改在這一段外面
export GTK_IM_MODULE=fcitx
export QT_IM_MODULE=fcitx
export XMODIFIERS=@im=fcitx
# 登入時啟動 fcitx5:要有畫面(WSLg 會設好 WAYLAND_DISPLAY 與 DISPLAY),而且還沒有在跑。
# 沒有畫面的登入(例如 ssh)不啟動:那樣起來的 fcitx5 用不了,還會擋住之後的啟動。
# --disable=wayland:WSLg 不讓程式使用 Wayland 的輸入法介面,fcitx5 照預設去要會被拒、接著自己結束;
# 不載入 wayland 模組,只走 X11 與 D-Bus 就留得住
if [ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ] && command -v fcitx5 > /dev/null 2>&1 &&
  ! pgrep -u "$(id -u)" -x fcitx5 > /dev/null 2>&1; then
  fcitx5 -d --disable=wayland > /dev/null 2>&1
fi
EOF
    printf '%s\n' "$FCITX_END"
  } > "$blk"
  if ((nb == 1)); then
    # 原地換掉:那一段留在原來的位置,使用者寫在它後面的設定才不會被它蓋過去
    awk -v b="$FCITX_BEGIN" -v e="$FCITX_END" -v blk="$blk" '
      $0 == b { while ((getline line < blk) > 0) print line; skip = 1; next }
      $0 == e { skip = 0; next }
      !skip { print }' "$f" > "$tmp"
    rc=$?
  else
    # awk 的 print 會補上結尾的換行:原檔最後一行沒有換行時,不會和新加的那一段黏在一起。
    # 原檔讀不出來就整個不做,不能只寫新的那一段回去
    rc=0
    if [[ -f "$f" ]]; then
      awk '{ print }' "$f" > "$tmp"
      rc=$?
    fi
    if ((rc == 0)); then
      cat "$blk" >> "$tmp"
      rc=$?
    fi
  fi
  # 用 cat 寫回去、不用 mv:保留原檔的權限,原檔是連結時也寫到它指的檔
  if ((rc == 0)); then
    cat "$tmp" > "$f"
    rc=$?
  fi
  rm -f "$tmp" "$blk"
  return "$rc"
}

# 有 Wayland 工作階段的桌面:im-config 在 Wayland 不起作用(26.04 的 im-config 已停止支援),
# 照 fcitx 官方 wiki 另外放兩個檔。檔名固定,重跑時覆寫同一份
write_wayland_fcitx5() {
  local auto="$HOME/.config/autostart" envd="$HOME/.config/environment.d"
  local src=/usr/share/applications/org.fcitx.Fcitx5.desktop
  mkdir -p "$auto" "$envd" || return 1
  if [[ -f "$src" ]]; then
    cp "$src" "$auto/org.fcitx.Fcitx5.desktop" || return 1
  else
    printf '%s\n' '[Desktop Entry]' 'Type=Application' 'Name=Fcitx 5' 'Exec=fcitx5' > "$auto/org.fcitx.Fcitx5.desktop" || return 1
  fi
  # 不全域設定 GTK_IM_MODULE:GTK 程式在 Wayland 上直接走 text-input 協定
  printf '%s\n' 'XMODIFIERS=@im=fcitx' 'QT_IM_MODULE=fcitx' > "$envd/90-fcitx5.conf" || return 1
}

configure_fcitx5() {
  local xin bp
  if is_wsl; then
    # WSL 沒有登入管理員去讀 im-config 的設定,所以就算裝了 xfce4 也只寫 ~/.profile
    write_profile_fcitx5
    case $? in
      0) ;;
      2)
        fail "SPECIAL:fcitx5" "家目錄的 .profile 裡 fcitx5 那一段的標記(# >>> init_script.sh fcitx5 >>> 與 # <<< … <<<)不成對、重複或順序顛倒,沒有動它:請先手動把那一段整理好或刪掉,再重跑"
        return 1
        ;;
      3)
        fail "SPECIAL:fcitx5" "家目錄的 .profile 讀不到,沒有動它:請檢查它的權限,再重跑"
        return 1
        ;;
      *)
        fail "SPECIAL:fcitx5" "fcitx5 的設定寫不進 ~/.profile(權限不足、或磁碟滿了?)"
        return 1
        ;;
    esac
    ok "fcitx5 的環境變數與啟動指令已寫進 ~/.profile(重新登入後生效)"
    # bash 登入時只讀 ~/.bash_profile、~/.bash_login、~/.profile 裡排最前面、存在的那一個
    bp=""
    if [[ -e "$HOME/.bash_profile" ]]; then bp="$HOME/.bash_profile"; elif [[ -e "$HOME/.bash_login" ]]; then bp="$HOME/.bash_login"; fi
    # 那個檔自己已經去讀 ~/.profile 的話就沒事:要是「. 或 source 後面接一個以 .profile 結尾的路徑」,後面接管線或 & 的不算
    # (在子 shell 裡讀,登入的 shell 拿不到)。有程式行以 CR 結尾的(CRLF)先說換行的事:那種檔 bash 其實讀不到 ~/.profile
    if [[ -n "$bp" ]] && grep -q -s -E $'^[[:blank:]]*[^#[:blank:]].*\r$' "$bp"; then
      note "這個帳號的 ~/${bp##*/} 是 CRLF 行尾(Windows 的換行),bash 讀它時會出錯,多半也讀不到 ~/.profile:請轉成 LF(sed -i 's/\\r\$//' ~/${bp##*/}),fcitx5 的設定才會生效"
    elif [[ -n "$bp" ]] && ! grep -q -s -E "^[^#]*(\\.|source)[[:space:]]+[^#[:space:]]*\\.profile[\"']?([[:blank:]]*(;|\\|\\||&&|&>|\$)|[[:blank:]]+[^|&;[:blank:]])" "$bp"; then
      note "這個帳號有 ~/.bash_profile 或 ~/.bash_login,bash 登入時不會去讀 ~/.profile:請在那個檔裡加一行 . ~/.profile,fcitx5 的設定才會生效"
    fi
    if ! has_systemd; then
      note "fcitx5 要有 D-Bus 的 session bus 才打得了字:這個 WSL 沒有開 systemd,請在 /etc/wsl.conf 的 [boot] 寫 systemd=true 後重啟 WSL,或自己啟動 dbus"
    fi
    return 0
  fi
  # im-config 看的是執行者:一般使用者改的是自己的 ~/.xinputrc;root 改的是全系統的預設
  # (/etc/X11/xinit/xinputrc),所有沒有自己 ~/.xinputrc 的使用者都會跟著變
  xin="$HOME/.xinputrc"
  if ((EUID == 0)); then xin=/etc/X11/xinit/xinputrc; fi
  if grep -q -s '^run_im fcitx5' "$xin"; then
    ok "im-config:已經選用 fcitx5(${xin})"
  else
    apt_install_for "SPECIAL:fcitx5" im-config im-config || return 1
    if run im-config -n fcitx5; then
      ok "im-config:X11 工作階段下次登入起使用 fcitx5(${xin})"
      if ((EUID == 0)); then
        note "用 root 執行 im-config,改的是全系統的預設輸入法(${xin}):所有沒有自己 ~/.xinputrc 的使用者,下次用 X11 工作階段登入都會改用 fcitx5"
      fi
    else
      fail "SPECIAL:fcitx5" "im-config -n fcitx5 失敗,請手動處理:~/.xinputrc 被手動改過、或這台沒有 systemd 的 journald 時會這樣(26.04 的 im-config 把訊息寫進系統日誌,可以用 journalctl -e 看)"
    fi
  fi
  if has_wayland_session; then
    if write_wayland_fcitx5; then
      ok "Wayland 工作階段:已寫 ~/.config/autostart/org.fcitx.Fcitx5.desktop 與 ~/.config/environment.d/90-fcitx5.conf"
      info "GNOME(Wayland)下候選字視窗看不到、或位置不對時,可以另外安裝 Kimpanel 擴充套件(這支腳本不處理)"
    else
      fail "SPECIAL:fcitx5" "Wayland 的 fcitx5 設定檔寫不進 ~/.config"
    fi
  fi
}

# fcitx5 讀輸入法清單的資料夾:$XDG_CONFIG_HOME/fcitx5,沒設就是 ~/.config/fcitx5。XDG_CONFIG_HOME 是相對路徑時 fcitx5 把它接在
# $HOME 後面(XDG 的規定是當成沒設,fcitx5 沒照這條);這裡照 fcitx5 的做法,寫的才是它讀的那一份
fcitx5_profile_dir() {
  local x="${XDG_CONFIG_HOME-}"
  if [[ -z "$x" ]]; then
    x="$HOME/.config"
  elif [[ "$x" != /* ]]; then
    x="$HOME/$x"
  fi
  printf '%s\n' "$x/fcitx5"
}

# $1 這份 fcitx5 輸入法清單算不算「還沒設定過」:空檔、或輸入法只有 keyboard-us 一項。讀不出來的當成設定過。
# 比之前先去掉每一行頭尾的空白與 CR:fcitx5 自己讀的時候也這樣做,不然它在用的清單會被當成沒有而整份蓋掉
fcitx5_list_unset() {
  [[ -r "$1" ]] || return 1
  awk '{ gsub(/^[ \t\r]+|[ \t\r]+$/, "") }
       /^\[/ { sec = $0 } sec ~ /^\[Groups\/[0-9]+\/Items\/[0-9]+\]$/ && /^Name=/ { n++; name = substr($0, 6) }
       END { exit !(n == 0 || (n == 1 && name == "keyboard-us")) }' "$1"
}

# 這個帳號的 fcitx5 有沒有在執行
fcitx5_running() {
  pgrep -u "$(id -u)" -x fcitx5 > /dev/null 2>&1
}

# 輸入法清單還沒設定過(沒有檔、空檔、只有英文鍵盤)時替使用者寫一份;fcitx5 正在執行就先結束它、等它真的結束再寫(它結束時會把自己的清單寫回去)。
# $@ = 英文鍵盤以外的輸入法(第一個當預設)。回傳 0 = 寫好了,2 = 已經有清單,3 = fcitx5 結束不了、沒寫,4 = 先結束了 fcitx5 才寫好,5 = 結束了卻寫不進去,其他 = 寫不進去
write_fcitx5_im_list() {
  local dir i=1 im stopped=0
  dir=$(fcitx5_profile_dir)
  if [[ -e "$dir/profile" ]] && ! fcitx5_list_unset "$dir/profile"; then return 2; fi
  if fcitx5_running; then
    pkill -TERM -u "$(id -u)" -x fcitx5 2> /dev/null
    for _ in {1..25}; do
      fcitx5_running || break
      sleep 0.2
    done
    fcitx5_running && return 3
    stopped=1
  fi
  (
    umask 077
    mkdir -p "$dir" || exit 1
    {
      printf '[Groups/0]\n# Group Name\nName=Default\n# Layout\nDefault Layout=us\n# Default Input Method\nDefaultIM=%s\n\n' "$1"
      printf '[Groups/0/Items/0]\n# Name\nName=keyboard-us\n# Layout\nLayout=\n\n'
      for im in "$@"; do
        printf '[Groups/0/Items/%d]\n# Name\nName=%s\n# Layout\nLayout=\n\n' "$i" "$im"
        i=$((i + 1))
      done
      printf '[GroupOrder]\n0=Default\n\n'
    } > "$dir/profile"
  ) || { ((stopped)) && return 5; return 1; }
  ((stopped)) && return 4
  return 0
}

# 清單裡放什麼:新酷音(fcitx5 這一項裝的);conf 也開了 fcitx5-cangjie、碼表也裝上了,才加倉頡五代
setup_fcitx5_im_list() {
  local names="英文鍵盤" rc again
  local -a ims=()
  pkg_installed fcitx5 || return 0
  if pkg_installed fcitx5-chewing; then
    ims+=(chewing)
    names+="、新酷音"
  fi
  if special_on fcitx5-cangjie && pkg_installed fcitx5-table-cangjie5; then
    ims+=(cangjie5)
    names+="、倉頡五代"
  fi
  ((${#ims[@]} > 0)) || return 0
  step "fcitx5 的輸入法清單"
  write_fcitx5_im_list "${ims[@]}"
  rc=$?
  case $rc in
    0 | 4) ok "已寫入輸入法清單:${names}(Ctrl+Space 切換中英,按住 Ctrl 連按 Space 輪換)" ;;
    2) ok "輸入法清單已經存在,不動(要增減輸入法請執行 fcitx5-configtool)" ;;
    # 5 秒後還在:可能沒有結束,也可能結束後又被別的東西啟動了,這裡分不出來,兩種都說
    3) note "fcitx5 正在執行,送了結束訊號 5 秒後還在(沒有結束,或又被啟動了),這次沒有寫入輸入法清單(它結束時會把自己的清單寫回去,蓋掉這裡寫的):請先結束 fcitx5 或登出,再執行一次這支腳本" ;;
    *) fail "SPECIAL:fcitx5" "輸入法清單寫不進 $(fcitx5_profile_dir)/profile(權限不足、或磁碟滿了?)" ;;
  esac
  # 回 5(先結束了 fcitx5,清單卻寫不進去):失敗已經記了,fcitx5 被結束的事一樣要說,並說怎麼重新啟動
  if ((rc == 4 || rc == 5)); then
    if is_wsl; then
      again="執行 fcitx5 -d --disable=wayland,或在 Windows 執行 wsl --terminate ${WSL_DISTRO_NAME:-<發行版名稱>} 再重開這個發行版"
    else
      again="執行 fcitx5 -d,或登出再登入"
    fi
    note "為了寫入輸入法清單,先結束了正在執行的 fcitx5(不先結束的話,它結束時會把自己的清單寫回去):要繼續用輸入法,請${again}"
  fi
  return 0
}

install_fcitx5() {
  local p
  # fcitx5-frontend-all:GTK、Qt 程式要用的輸入法模組。它平常是靠 fcitx5 的 Recommends 帶進來的,
  # 但 fcitx5 先前若是不帶 Recommends 裝的,apt 之後不會自己補,所以明確列出來
  local -a pkgs=(fcitx5 fcitx5-frontend-all fcitx5-chinese-addons fcitx5-config-qt fcitx5-chewing) miss=()
  step "SPECIAL fcitx5"
  # 看套件、不只看有沒有 fcitx5 指令:只裝了 fcitx5 本體的機器,新酷音等輸入法也要補上
  for p in "${pkgs[@]}"; do
    pkg_installed "$p" || miss+=("$p")
  done
  if ((${#miss[@]} == 0)); then
    ok "fcitx5 與輸入法套件已安裝"
    keep_packages "${pkgs[@]}"
  # 明確要 Recommends:GTK、Qt 程式要用的輸入法模組是靠它帶進來的
  elif ! apt_get -y --install-recommends install "${pkgs[@]}"; then
    fail "SPECIAL:fcitx5" "apt-get install ${pkgs[*]} 失敗(原因在上面 apt 的訊息裡)"
    return 1
  else
    ok "已安裝 ${pkgs[*]}"
  fi
  configure_fcitx5
}

# 倉頡:裝 fcitx5-table-extra 整包(24.04 的腳本是從 GitHub 抓原始碼來編譯,裝進的也是整包碼表)
install_cangjie() {
  local -a tables=()
  step "SPECIAL fcitx5-cangjie"
  if pkg_installed fcitx5-table-extra && pkg_installed fcitx5-table-cangjie5; then
    ok "fcitx5-table-extra 已安裝"
    keep_packages fcitx5-table-extra fcitx5-table-cangjie5
    return 0
  fi
  # fcitx5-table-extra 本身沒有碼表,倉頡等碼表都列在它的 Recommends:把那份清單明確交給 apt 安裝(這台設成不裝 Recommends 時 apt 不會自己補)。
  # LC_ALL=C:apt 的輸出會跟著語系翻譯(zh_TW 下「Recommends:」會變成中文),要比對文字就得固定成英文
  mapfile -t tables < <("${SUDO[@]}" env LC_ALL=C apt-cache depends fcitx5-table-extra 2> /dev/null |
    awk '$1 == "Recommends:" && $2 !~ /^</ { print $2 }')
  if ! apt_get -y install fcitx5-table-extra "${tables[@]}"; then
    fail "SPECIAL:fcitx5-cangjie" "apt-get install fcitx5-table-extra 與碼表失敗(原因在上面 apt 的訊息裡)"
    return 1
  fi
  if ! pkg_installed fcitx5-table-cangjie5; then
    fail "SPECIAL:fcitx5-cangjie" "fcitx5-table-extra 裝了,但倉頡的碼表(fcitx5-table-cangjie5)沒有裝上"
    return 1
  fi
  ok "已安裝 fcitx5-table-extra(倉頡、速成、行列等 ${#tables[@]} 個碼表)"
}

# 把 stdin 的內容裝成 $2(權限 $1)。先寫暫存檔、再用 install 放過去:權限不受 umask 影響。
# umask 077 的環境下直接用 tee 建檔,別人會讀不到;apt 是用 _apt 這個使用者去讀來源檔的
install_file() {
  local tmp rc
  tmp=$(mktmp) || return 1
  cat > "$tmp" && run "${SUDO[@]}" install -m "$1" "$tmp" "$2"
  rc=$?
  rm -f "$tmp"
  return "$rc"
}

# $1 = 樣式(ERE:套件庫的主機與路徑)。印出有沒被註解的行指到那個套件庫的來源檔,一行一個;沒有就不印。
# 不看檔名:24.04 的腳本寫的是 .list,套件自己寫的是 .sources,URI 也不一樣
vendor_source_files() {
  # 用 sudo 去讀:來源檔可能只有 root 讀得到(在 umask 077 的環境下建的);讀不到就當成沒有、再加一個的話,
  # 同一個套件庫會有兩個檔各配不同的金鑰,apt 整個不能用
  "${SUDO[@]}" grep -lsE "^[^#]*$1" \
    /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources
}

# 裝廠商自己的套件庫裡的套件(Chrome、Edge、VS Code)。$1 = 項目 $2 = 套件 $3 = 判斷來源加過沒的樣式(ERE,接在主機/ 後面) $4 = 來源檔名
# $5 = URI $6 = 金鑰檔名 $7 = google 時是 Google 的套件庫,不給是 Microsoft 的(主機、金鑰的網址、訊息裡的名稱跟著換)。
# 來源檔的檔名、URI、金鑰路徑都照套件自己之後會寫的:同一個 URI 若有兩個檔各配不同的金鑰路徑,apt-get update 會整個失敗
install_vendor_package() {
  local item="$1" pkg="$2" pat="$3" src="/etc/apt/sources.list.d/$4" uri="$5" key="/usr/share/keyrings/$6"
  local who=Microsoft host=packages.microsoft.com keyurl=https://packages.microsoft.com/keys/microsoft.asc
  local upd=ok cand tmp stage="" files
  local -a only=()
  if [[ "${7-}" == google ]]; then
    who=Google host=dl.google.com keyurl=https://dl.google.com/linux/linux_signing_key.pub
  fi
  # 看有沒有印出檔名、不看結束碼:要看的檔有一個不在時(例如 sources.list.d 裡沒有 .list 檔),grep -l 對到了也回 2
  files=$(vendor_source_files "${host//./\\.}/${pat}")
  if [[ -n "$files" ]]; then
    info "apt 來源已經有了,不重加"
  else
    apt_install_for "$item" curl curl ca-certificates || return 1
    apt_install_for "$item" gpg gpg || return 1
    tmp=$(mktmp) || {
      fail "$item" "建不出暫存檔"
      return 1
    }
    if ! curl -fsSL --connect-timeout 10 --max-time 60 "$keyurl" |
      gpg --dearmor > "$tmp" || [[ ! -s "$tmp" ]]; then
      rm -f "$tmp"
      fail "$item" "下載 ${who} 的套件金鑰失敗"
      return 1
    fi
    # 新來源先寫在暫存檔,下面的 update 與找套件都只看它,找得到套件才寫進 sources.list.d:中途被中斷時不會留下這個來源。
    # 檔名要 .sources 結尾:apt 看副檔名決定用哪一種格式讀
    stage="${tmp}.sources"
    # TMPDIR 是相對路徑時:apt 把不是 /、./、../ 開頭的路徑接在 /etc/apt/ 後面,讀不到也只警告,看起來會像套件庫沒有這個套件。
    # 補 ./:apt 照目前的資料夾找,資料夾在執行中被改名或搬走也找得到
    [[ "$stage" == /* || "$stage" == ./* || "$stage" == ../* ]] || stage="./${stage}"
    if ! run "${SUDO[@]}" install -m 0644 "$tmp" "$key" ||
      ! printf 'Types: deb\nURIs: %s\nSuites: stable\nComponents: main\nSigned-By: %s\n' "$uri" "$key" > "$stage"; then
      rm -f "$tmp" "$stage"
      fail "$item" "寫不進 ${key} 或暫存檔 ${stage}"
      return 1
    fi
    rm -f "$tmp"
    # List-Cleanup=0:只看這一個來源時,apt 會把其他來源的套件清單當成用不到的刪掉
    only=(-o "Dir::Etc::sourcelist=${stage}" -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0)
    # 和 apt_update 同樣的選項。回非零先不放棄(之前抓過的清單可能還在),下面看 apt 找不找得到這個套件
    apt_wait -o APT::Update::Error-Mode=any -o Acquire::http::Timeout=10 "${only[@]}" -y update || upd=failed
  fi
  # 這個架構有沒有套件,看 apt 找不找得到候選版本(Edge 只出 amd64;套件庫自己列的架構不準)。LC_ALL=C:zh_TW 下 apt 把
  # 「Candidate:」印成中文。用 sudo 問:來源檔只有 root 讀得到時,一般使用者執行 apt-cache 會問不出結果。
  # 名稱後面接這台的架構:來源寫死別的架構時(24.04 的腳本寫 arch=amd64),apt 照樣抓那個架構的清單,只給名稱會找到「套件:amd64」而去裝
  cand=$("${SUDO[@]}" env LC_ALL=C apt-cache "${only[@]}" policy "${pkg}:$(dpkg --print-architecture)" 2> /dev/null | awk '/Candidate:/ { print $2 }')
  if [[ -z "$cand" || "$cand" == "(none)" ]]; then
    if [[ -n "$stage" ]]; then
      rm -f "$stage"
      if [[ "$upd" == failed ]]; then
        fail "$item" "${who} 套件庫(${uri})的 apt-get update 失敗,apt 找不到 ${pkg}"
        return 1
      fi
      skip "$item" "套件庫沒有 $(dpkg --print-architecture) 架構的 ${pkg}"
      return 0
    fi
    # 來源原本就有、卻找不到套件:多半是那個來源被停用、金鑰不見、只開給別的架構(24.04 的腳本固定寫 arch=amd64),
    # 或前面的 apt-get update 失敗了。也可能是套件庫沒有這個架構的版本(Edge 只出 amd64):這裡分不出來,訊息兩種都說
    fail "$item" "已經有 apt 來源,但 apt 找不到 ${pkg}:請檢查 ${files//$'\n'/、} 裡指向 ${host} 的來源(被停用、金鑰不見、或只開給別的架構?這台是 $(dpkg --print-architecture))與上面 apt-get update 的訊息;要讓腳本重新判斷,刪掉那個來源(檔裡還有別的來源時只刪指向 ${host} 的那一段):下一次執行時,套件庫有這個架構的 ${pkg} 就加來源並安裝,沒有就列為跳過"
    return 1
  fi
  if [[ -n "$stage" ]]; then
    if ! install_file 0644 "$src" < "$stage"; then
      rm -f "$stage"
      fail "$item" "寫不進 ${src}"
      return 1
    fi
    rm -f "$stage"
  fi
  if ! apt_get -y install "$pkg"; then
    fail "$item" "apt-get install ${pkg} 失敗(原因在上面 apt 的訊息裡)"
    return 1
  fi
  ok "已安裝 ${pkg} ${cand}"
}

# Windows 的字型給 Linux 的 GUI 程式用;只有 WSL 才有 /mnt/c。$1 = 失敗時記在哪一項
setup_windows_fonts() {
  if [[ -e /etc/fonts/local.conf ]]; then
    info "/etc/fonts/local.conf 已經存在,不改"
    return 0
  fi
  if [[ ! -d /mnt/c/Windows/Fonts ]]; then
    info "沒有 /mnt/c/Windows/Fonts(Windows 的 C 槽沒有掛進來?),這次不設定 Windows 字型"
    return 0
  fi
  apt_install_for "$1" fc-cache fontconfig || return 1
  if ! printf '%s\n' '<?xml version="1.0"?><!DOCTYPE fontconfig SYSTEM "fonts.dtd"><fontconfig><dir>/mnt/c/Windows/Fonts</dir></fontconfig>' |
    install_file 0644 /etc/fonts/local.conf || ! run "${SUDO[@]}" fc-cache -f; then
    fail "$1" "設定 Windows 字型(/etc/fonts/local.conf、fc-cache)失敗"
    return 1
  fi
  ok "字型:/etc/fonts/local.conf 加入 /mnt/c/Windows/Fonts"
}

install_chrome() {
  step "SPECIAL google-chrome"
  if is_wsl; then setup_windows_fonts "SPECIAL:google-chrome"; fi
  if pkg_installed google-chrome-stable; then
    ok "Chrome 已安裝"
    keep_packages google-chrome-stable
    return 0
  fi
  # 樣式認兩種網址:舊版套件與手動加的來源寫 chrome/deb,套件現在寫的是 chrome-stable/deb
  install_vendor_package "SPECIAL:google-chrome" google-chrome-stable 'linux/chrome(-stable)?/deb' \
    google-chrome.sources https://dl.google.com/linux/chrome-stable/deb/ google-chrome.gpg google
}

install_edge() {
  step "SPECIAL microsoft-edge"
  if is_wsl; then setup_windows_fonts "SPECIAL:microsoft-edge"; fi
  if pkg_installed microsoft-edge-stable; then
    ok "Edge 已安裝"
    keep_packages microsoft-edge-stable
    return 0
  fi
  install_vendor_package "SPECIAL:microsoft-edge" microsoft-edge-stable 'repos/edge' \
    microsoft-edge.sources https://packages.microsoft.com/repos/edge-stable microsoft-edge.gpg
}

# xfce4 這一組:fcitx5、fcitx5-cangjie、google-chrome、microsoft-edge 要 conf 也開了 xfce4 才處理(同 24.04;google-chrome 是這一版加的)
install_xfce4_group() {
  local n
  if ! special_on xfce4; then
    for n in fcitx5 fcitx5-cangjie google-chrome microsoft-edge; do
      if special_on "$n"; then
        step "SPECIAL ${n}"
        skip "SPECIAL:${n}" "conf 沒有開 xfce4(${n} 要和 xfce4 一起開)"
      fi
    done
    return 0
  fi
  if ! gui_allowed; then
    for n in xfce4 fcitx5 fcitx5-cangjie google-chrome microsoft-edge; do
      if special_on "$n"; then
        step "SPECIAL ${n}"
        skip "SPECIAL:${n}" "不是 WSL,也還沒有裝桌面,GUI 程式不安裝"
      fi
    done
    return 0
  fi
  install_xfce4
  if special_on fcitx5; then install_fcitx5; fi
  if special_on fcitx5-cangjie; then install_cangjie; fi
  # 排在倉頡之後:清單裡要不要放倉頡,要看它裝上了沒
  if special_on fcitx5; then setup_fcitx5_im_list; fi
  if special_on google-chrome; then install_chrome; fi
  if special_on microsoft-edge; then install_edge; fi
  return 0
}

# VS Code:conf 要同時開 nodejs 與 vscode;不看 xfce4、Edge(24.04 的腳本誤用了檢查 Edge 留下的變數)
install_vscode() {
  special_on vscode || return 0
  step "SPECIAL vscode"
  if ! special_on nodejs; then
    skip "SPECIAL:vscode" "conf 沒有開 nodejs(vscode 要和 nodejs 一起開)"
    return 0
  fi
  if ! gui_allowed; then
    skip "SPECIAL:vscode" "不是 WSL,也還沒有裝桌面,GUI 程式不安裝"
    return 0
  fi
  # 看套件、不看 PATH 上有沒有 code:devcontainer 的映像自己帶一個 /usr/local/bin/code,那不是 VS Code
  if pkg_installed code; then
    ok "VS Code 已安裝"
    keep_packages code
    return 0
  fi
  install_vendor_package "SPECIAL:vscode" code 'repos/(code|vscode)' \
    vscode.sources https://packages.microsoft.com/repos/code microsoft.gpg
}

# 24.04 的腳本只要開了 xfce4 就把 DISPLAY 寫進 ~/.bashrc(沒有 WSLg 時接 VcXsrv 的做法)。
# 這一版不再寫;那一行還在、沒被註解掉時只提醒,不改使用者的 ~/.bashrc
warn_legacy_display() {
  local f="$HOME/.bashrc" n
  [[ -f "$f" ]] || return 0
  n=$(grep -n -m 1 -E '^[[:space:]]*export[[:space:]]+DISPLAY=.*ip route' "$f" | cut -d: -f1)
  [[ -n "$n" ]] || return 0
  note "${f} 第 ${n} 行是 24.04 的腳本留下的 DISPLAY 設定:它會蓋掉 WSLg 或桌面給的 DISPLAY,GUI 程式會開不起來,請自行把那一行註解掉"
}

# 同 24.04:不看 conf,一律裝繁體中文語言套件並產生這幾個語系
install_locale() {
  local have l
  local -a miss=()
  step "語系(language-pack-zh-hant、locale-gen)"
  apt_get -y install language-pack-zh-hant || fail "語系" "apt-get install language-pack-zh-hant 失敗(原因在上面 apt 的訊息裡)"
  if ! run "${SUDO[@]}" locale-gen zh_TW zh_TW.UTF-8 zh_CN.UTF-8 en_US.UTF-8; then
    fail "語系" "locale-gen 失敗(原因在上面的訊息裡)"
    return 1
  fi
  # locale-gen 有些失敗仍然回 0,所以另外確認這四個語系真的都產生了(locale -a 把 UTF-8 寫成 utf8)
  have=$(locale -a 2> /dev/null)
  for l in zh_TW zh_TW.utf8 zh_CN.utf8 en_US.utf8; do
    grep -q -x -i -F -- "$l" <<< "$have" || miss+=("$l")
  done
  if ((${#miss[@]} > 0)); then
    fail "語系" "locale-gen 跑完了,但 locale -a 裡沒有:${miss[*]}(原因在上面的訊息裡)"
    return 1
  fi
  ok "語系已產生(zh_TW、zh_TW.UTF-8、zh_CN.UTF-8、en_US.UTF-8)"
}

# 目前的時區:看 /etc/localtime 指到哪裡(26.04 的 tzdata 已經不維護 /etc/timezone)。
# 不是連結、或指到別處時印空的
current_timezone() {
  local link
  link=$(readlink /etc/localtime 2> /dev/null) || return 0
  [[ "$link" == *zoneinfo/* ]] && printf '%s\n' "${link##*zoneinfo/}"
  return 0
}

# 讓 /etc/timezone 和時區一致(24.04 的程式還會讀它,例如 python3-tzlocal;26.04 的不讀了)。$1 = 時區 $2 = always 或 existing:
# 沒有 systemd 時一律寫(always);有 systemd 時 timedatectl 不會改這個檔,它原本就在才跟著補上(existing)
sync_etc_timezone() {
  [[ "$2" == existing && ! -e /etc/timezone ]] && return 0
  [[ "$(cat /etc/timezone 2> /dev/null)" == "$1" ]] && return 0
  # 掛載進來的檔(容器把宿主機的 /etc/timezone 掛進來)換不掉,也不該由這裡改:提醒一行,不算失敗
  if mountpoint -q /etc/timezone; then
    note "/etc/timezone 是掛載進來的檔,沒有改它(它寫的是 $(head -n 1 /etc/timezone 2> /dev/null)):要一致請改掛載的來源"
    return 0
  fi
  printf '%s\n' "$1" | install_file 0644 /etc/timezone
}

# $1 = conf 的 TIMEZONE。沒寫或無效時不猜、不改,記成失敗
# (24.04 的腳本會默默改用 Asia/Shanghai,或用 grep 找到的第一個相近名稱)
set_timezone() {
  local tz="$1" cur link mode=always
  step "時區"
  if has_systemd; then mode=existing; fi
  if [[ -z "$tz" ]]; then
    fail "TIMEZONE" "conf 沒有寫 |TIMEZONE:<時區>,時區維持原樣"
    return 1
  fi
  if [[ ! -d /usr/share/zoneinfo ]]; then
    fail "TIMEZONE" "這台沒有時區資料(/usr/share/zoneinfo,套件 tzdata),時區維持原樣:先執行 sudo apt-get install tzdata 再重跑"
    return 1
  fi
  # 名稱只能是 zoneinfo 底下的相對路徑,而且那個檔要真的是時區資料(開頭是 TZif):同一個資料夾裡還有 leapseconds 這類不是時區的檔。
  # 還要擋掉指到 zoneinfo 外面的連結:裡面的 localtime 指回 /etc/localtime,拿它當時區會讓 /etc/localtime 指向自己
  link=$(readlink "/usr/share/zoneinfo/$tz" 2> /dev/null)
  if [[ ! "$tz" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] ||
    [[ "$(head -c 4 "/usr/share/zoneinfo/$tz" 2> /dev/null)" != TZif ]] ||
    [[ "$link" == /* && "$link" != /usr/share/zoneinfo/* ]]; then
    fail "TIMEZONE" "「${tz}」不是有效的時區,時區維持原樣:名稱要和 /usr/share/zoneinfo 底下的檔名一樣(例如 Asia/Taipei),請改 conf 的 |TIMEZONE: 那一行。US/Pacific 這類舊名稱在 24.04 以上要另外安裝 tzdata-legacy 才有"
    return 1
  fi
  cur=$(current_timezone)
  if [[ "$cur" == "$tz" ]]; then
    # /etc/timezone 還停在舊的時區(上次改到一半、或先前只用 timedatectl 改)的話,這裡補上
    if ! sync_etc_timezone "$tz" "$mode"; then
      fail "TIMEZONE" "時區已是 ${tz},但寫不進 /etc/timezone(原因在上面的訊息裡)"
      return 1
    fi
    ok "時區已是 ${tz}"
    return 0
  fi
  if has_systemd; then
    if ! run "${SUDO[@]}" timedatectl set-timezone "$tz"; then
      fail "TIMEZONE" "timedatectl set-timezone ${tz} 失敗(原因在上面的訊息裡)"
      return 1
    fi
    if ! sync_etc_timezone "$tz" existing; then
      fail "TIMEZONE" "時區已改成 ${tz},但寫不進 /etc/timezone(原因在上面的訊息裡)"
      return 1
    fi
  else
    # 沒有 systemd 就沒有 timedatectl 可用:直接改連結
    if ! run "${SUDO[@]}" ln -sfn "/usr/share/zoneinfo/$tz" /etc/localtime; then
      fail "TIMEZONE" "改寫 /etc/localtime 失敗(原因在上面的訊息裡),時區維持原樣"
      return 1
    fi
    if ! sync_etc_timezone "$tz" always; then
      fail "TIMEZONE" "/etc/localtime 已經改成 ${tz},但寫不進 /etc/timezone(原因在上面的訊息裡);排除後再執行一次會補上"
      return 1
    fi
  fi
  ok "時區:${cur:-(未知)} → ${tz}"
  if is_wsl; then
    note "WSL 預設每次啟動都用 Windows 的時區蓋掉這裡的設定:要固定成 ${tz},請改 Windows 的時區,或在 /etc/wsl.conf 的 [time] 寫 useWindowsTimezone=false"
  fi
  return 0
}

# ══ 主流程 ═════════════════════════════════════════════════

# 印出三份清單;有失敗項目就回 1
summary() {
  local x
  say ""
  say "════ 結果 ════"
  say "   失敗 ${#FAILED[@]} 項、跳過 ${#SKIPPED[@]} 項、注意 ${#NOTES[@]} 項"
  if ((${#FAILED[@]} > 0)); then
    err "   失敗的項目:"
    for x in "${FAILED[@]}"; do err "     ✗ ${x}"; done
  fi
  if ((${#SKIPPED[@]} > 0)); then
    say "   跳過的項目:"
    for x in "${SKIPPED[@]}"; do say "     - ${x}"; done
  fi
  if ((${#NOTES[@]} > 0)); then
    say "   注意事項:"
    for x in "${NOTES[@]}"; do say "     ! ${x}"; done
  fi
  say "   log:${LOG_FILE}"
  if ((${#FAILED[@]} > 0)); then
    err "   排除上面的原因後再執行一次:${SELF}(已經做好的部分會跳過)"
    return 1
  fi
  return 0
}

main() {
  local env_desc
  if (($# > 1)); then
    echo "✗ 多餘的參數:${*:2}" >&2
    usage >&2
    return 1
  fi
  case "${1-}" in
    "") ;;
    -h | --help)
      usage
      return 0
      ;;
    *)
      echo "✗ 不認得的參數:$1" >&2
      usage >&2
      return 1
      ;;
  esac
  if [[ ! -f "$CONF_FILE" ]]; then
    echo "✗ 找不到設定檔:${CONF_FILE}" >&2
    return 1
  fi
  if [[ ! -r "$CONF_FILE" ]]; then
    echo "✗ 讀不到設定檔(權限不足?):${CONF_FILE}" >&2
    return 1
  fi
  if [[ -z "${HOME-}" ]]; then
    echo "✗ 環境變數 HOME 沒有設定" >&2
    return 1
  fi
  # 檔名帶 PID:只到秒的話,同一秒內另一個使用者再跑一次會撞名,
  # 而 /tmp 不讓人(包括 root)寫別人建的檔
  LOG_FILE="/tmp/${SCRIPT_NAME}.$(date -u +%Y%m%d%H%M%S).$$.log"
  # 真的寫一行進去才算數:磁碟滿的時候,只建空檔會成功
  if ! printf '# %s %s\n' "$SCRIPT_NAME" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$LOG_FILE"; then
    echo "✗ 寫不進 log 檔(/tmp 滿了、或不能寫?):${LOG_FILE}" >&2
    return 1
  fi

  trap 'on_signal INT 130' INT
  trap 'on_signal TERM 143' TERM
  trap 'on_signal HUP 129' HUP
  # 這次執行的暫存檔都放進一個資料夾,不管怎麼結束(含被中斷)都刪掉
  WORK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/init_script.tmp.XXXXXX") || {
    echo "✗ 建不出暫存資料夾" >&2
    return 1
  }
  trap 'rm -rf "$WORK_TMP"' EXIT
  ensure_sbin_path

  say "▶ ${SCRIPT_NAME}(conf:${CONF_FILE})"
  env_desc="$(is_container && echo 在容器裡 || echo 不在容器裡)"
  env_desc+="、$(has_systemd && echo 有 || echo 沒有) systemd"
  env_desc+="、$(is_wsl && echo 是 || echo 不是) WSL"
  env_desc+="、$(has_desktop && echo 有 || echo 沒有)桌面"
  info "環境:${env_desc}"
  if ! check_os || ! init_sudo || ! check_network; then
    info "log:${LOG_FILE}"
    return 1
  fi

  RUN_START=$(date +%s)
  load_special
  check_conf_lines
  apt_update_upgrade
  install_packages
  install_nodejs_group
  install_xfce4_group
  install_vscode
  install_locale
  set_timezone "$(conf_timezone)"
  apt_cleanup
  note_kept_conffiles
  warn_legacy_display
  summary
}

# 直接執行才進入 main;被 source(測試載入函式)時不執行
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
