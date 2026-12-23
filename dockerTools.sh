#!/usr/bin/env bash
###ANEW:20261223a
# ============================================================
# dockerTools.sh — 這台機器上的 docker:檢查狀況、安裝、docker-compose 轉呼叫腳本(互動選單)
#
# 用法:
#   ./dockerTools.sh                  # 開選單
#   ./dockerTools.sh status           # 檢查目前的 docker 狀況(只看,不改任何東西)
#   ./dockerTools.sh install          # 安裝 docker(Docker 官方的 apt 套件庫)
#   ./dockerTools.sh docker-compose   # 安裝 docker-compose 轉呼叫腳本(docker-compose → docker compose)
#   ./dockerTools.sh --help           # 印用法與功能清單
#
# 「這台機器」= 這支工具當下所在的那一台:在容器裡執行,看的就是容器裡的 docker 指令
# (daemon 可能是宿主機的,也就是 DooD)。
# install 只在「不是 WSL、不是容器、有 systemd 的 Ubuntu 24.04 以上」安裝;WSL 的 docker 由 Windows 的 Docker Desktop 提供。
# 安裝過程同時寫到 /tmp/dockerTools.sh.<UTC 時間>.<PID>.log。
#
# 需要:status 不需要別的指令(WSL 上會用 wsl.exe 看 Docker Desktop 有沒有在執行,不能執行它也沒關係);
#       install 要 apt-get、dpkg,不是 root 時要有 sudo;
#       docker-compose 要先有 docker 指令與 compose plugin。
# ============================================================

# 這支腳本用了 bash 才有的寫法。被 sh(dash)執行時先說清楚,不要讓它印一串語法錯誤
if [ -z "${BASH_VERSION:-}" ]; then
  echo "✗ 請用 bash 執行:bash \"$0\"" >&2
  exit 1
fi

set -uo pipefail
# 使用者的環境若匯出了 CDPATH,cd 會把目的地印出來;這支腳本用不到 CDPATH,直接拿掉
unset CDPATH

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
# 提示訊息裡印的工具名稱:照執行時的寫法,要能整行複製去執行:
# 沒有路徑(bash dockerTools.sh)時補上 ./;含空白時加上跳脫字元
SELF="$0"
[[ "$SELF" == */* ]] || SELF="./$SELF"
[[ "$SELF" == *[[:space:]]* ]] && printf -v SELF '%q' "$SELF"
# 檔案沒有執行權限(用 bash ~/x_script/xxx.sh 這種寫法執行)時,提示前面要加 bash 才貼得回去
[[ -x "${BASH_SOURCE[0]}" ]] || SELF="bash $SELF"

LOG_FILE=""   # install 才建 log 檔
FROM_MENU=0   # main 開選單時設成 1:從選單選 install 要先問 y/N(選單上按錯一個鍵就會開始整機升級)
SUDO=(sudo)   # init_sudo 發現自己是 root 時改成空的
WORK_TMP=""   # main 才建;這次執行的暫存檔都放裡面,結束時整個刪掉
DOCKER_PATH="" DOCKER_SAID="" DOCKER_NEEDTTY=0   # docker_cli 的結果

WRAPPER=/usr/local/bin/docker-compose
# 轉呼叫腳本裡的這一行用來認出「是這支工具寫的」
WRAPPER_MARK='# dockerTools.sh:docker-compose -> docker compose'

# 新增功能:寫一個 cmd_<功能名> 函式(連字號改成底線),再在這裡加一行「功能名|一句話說明」;選單框架不用動
COMMANDS=(
  "status|檢查目前的 docker 狀況(這台機器上的)"
  "install|安裝 docker(Docker 官方的 apt 套件庫)"
  "docker-compose|安裝 docker-compose 轉呼叫腳本(docker-compose → docker compose)"
)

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
  err "  apt 若是做到一半被打斷,依序執行 sudo dpkg --configure -a、sudo apt-get -f install(前一個印出錯誤也照做後一個),再重新安裝"
  err "  docker 套件已經裝上時,重新安裝只會說已經有 docker 指令、不再做後面的步驟:請用 ${SELF} status 看還缺什麼(例如 docker 群組)"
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

env_desc() {
  local d
  d="$(is_container && echo 在容器裡 || echo 不在容器裡)"
  d+="、$(has_systemd && echo 有 || echo 沒有) systemd"
  d+="、$(is_wsl && echo 是 || echo 不是) WSL"
  printf '%s\n' "$d"
}

# 加上時間上限執行 $2…(上限 $1 秒,時間到 2 秒後直接殺掉),不給終端機(26.04 的 timeout 遇到要讀終端機的指令會跟著停住),
# 訊息固定成英文。語系用 env 設:寫成「LC_ALL=… 指令」的話 bash 自己也跟著換,使用者的 LC_ALL 無效時換回來會多印一行警告
limit() {
  env LC_ALL=C.UTF-8 setsid -w timeout -k 2 "$@" < /dev/null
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

# PATH 上的 docker 能不能用。回傳 0 = 能用,1 = 找不到,2 = 找得到、卻不能執行,3 = 找得到、但 10 秒沒有回應。
# 結果放在 DOCKER_PATH(路徑)、DOCKER_SAID(能用時是版本那一行,不能執行時是它印的第一行)、DOCKER_NEEDTTY(sudo 說要終端機)
docker_cli() {
  local o e rc t0 waited sout="" serr="" line low n=0
  local -a lines=()
  DOCKER_SAID="" DOCKER_NEEDTTY=0
  DOCKER_PATH=$(type -P docker)
  [[ -n "$DOCKER_PATH" ]] || return 1
  # stdout、stderr 分開收:能用的 docker 印到 stderr 的警告不能混進版本那一行。暫存檔建不出來時照樣檢查,只是拿不到它印的字
  if ! { o=$(mktmp) && e=$(mktmp); }; then o=/dev/null e=/dev/null; fi
  t0=$(uptime_s)
  # 同 limit,但重導向要寫在指令本身、外層丟掉 bash 自己的 stderr:timeout 被殺掉時 bash 印的那一行 Killed 不能進暫存檔
  { env LC_ALL=C.UTF-8 setsid -w timeout -k 2 10 docker --version > "$o" 2> "$e" < /dev/null; } 2> /dev/null
  rc=$?
  waited=$(($(uptime_s) - t0))
  IFS= read -r -N 65536 sout < "$o"
  IFS= read -r -N 65536 serr < "$e"
  [[ "$o" == /dev/null ]] || rm -f "$o" "$e"
  if ((rc == 0)); then
    DOCKER_SAID=${sout%%$'\n'*}
    return 0
  fi
  # 124、137 可能是 timeout 給的,也可能是 docker 自己回的:真的等到時間上限(整數秒相差 9 以上)才算沒有回應
  ((rc == 124 || rc == 137)) && ((waited >= 9)) && return 3
  # 看它印的前 20 個不是空的行(先 stderr):第一行拿來顯示;sudo 的訊息可能排在別的警告後面,所以不只看第一行。
  # 用 mapfile 分行、不用 read:UTF-8 語系下 read 會把不是 UTF-8 的位元組(例如 Big5 的字)連後面的換行當成一個字
  mapfile -t lines <<< "$serr"$'\n'"$sout"
  for line in "${lines[@]}"; do
    line=${line%$'\r'}
    [[ -n "$line" ]] || continue
    ((n == 0)) && DOCKER_SAID=$line
    n=$((n + 1))
    low=${line,,}
    [[ "$low" == sudo:*"terminal is required"* || "$low" == sudo:*"must have a tty"* ]] && DOCKER_NEEDTTY=1
    ((n < 20)) || break
  done
  return 2
}

# WSL 上:Windows 的 Docker Desktop 有沒有在執行。回傳 0 = 有,1 = 沒有,2 = 查不出來(這個發行版不能執行 wsl.exe)。
# 看的是 Docker Desktop 自己的發行版 docker-desktop 有沒有在跑。wsl.exe 印的是 UTF-16,先把 NUL 與 CR 拿掉
docker_desktop_running() {
  local out
  out=$(timeout -k 2 10 wsl.exe -l --running -q 2> /dev/null | tr -d '\0\r') || return 2
  # 能執行的話,清單裡至少有這個發行版自己;空的就當成查不出來
  [[ -n "$out" ]] || return 2
  grep -q -x 'docker-desktop' <<< "$out"
}

# WSL 上沒有能用的 docker 指令時,說明是哪一種情況、下一步做什麼。
# $1 = PATH 上找得到、卻不能執行的那個 docker(沒有就給空的)
wsl_docker_hint() {
  local name="${WSL_DISTRO_NAME:+(${WSL_DISTRO_NAME})}" target
  target=$(readlink /usr/bin/docker 2> /dev/null)
  # 指到別處的失效連結不是 Docker Desktop 的,照一般情況處理;PATH 前面另有不能執行、又不是提示腳本的 docker 時先說它。
  # 提示腳本用它自己印的那一句認:只看「WSL integration」這幾個字的話,自己壞掉的腳本註解裡剛好有,也會被當成提示腳本
  if [[ -L /usr/bin/docker && ! -e /usr/bin/docker && "$target" == */docker-desktop/* ]] &&
    { [[ -z "$1" ]] || grep -q -s -F 'could not be found in this WSL 2 distro' "$1"; }; then
    # 開了 WSL integration 時,/usr/bin/docker 是 Docker Desktop 建的連結;它指的地方不在,就是 Docker Desktop 那一端
    # 還沒準備好(它啟動的過程中會短暫這樣)
    info "        /usr/bin/docker 是指向 Docker Desktop 的連結(${target}),目前失效:"
    info "        請啟動 Windows 上的 Docker Desktop,等它啟動完成後再試"
  elif [[ -n "$1" ]] && grep -q -s -F 'could not be found in this WSL 2 distro' "$1"; then
    # PATH 上只有 Docker Desktop 放在 Windows 那邊的提示腳本:沒開 WSL integration 是這樣,Docker Desktop 沒在執行也是這樣
    # (它退出時有時會把 docker 指令一起移掉),所以要另外看它有沒有在執行
    docker_desktop_running
    case $? in
      0)
        info "        它是 Docker Desktop 放在 Windows 那邊的提示腳本,不是 docker:"
        info "        Docker Desktop 有在執行,但這個發行版還沒開 WSL integration。"
        info "        請在 Docker Desktop 的 Settings → Resources → WSL integration 開啟這個發行版${name}"
        ;;
      1)
        info "        它是 Docker Desktop 放在 Windows 那邊的提示腳本,不是 docker:Windows 上的 Docker Desktop 沒在執行。"
        info "        請啟動 Docker Desktop,等它啟動完成後再試(啟動後還是不行,再到它的 Settings → Resources →"
        info "        WSL integration 看這個發行版${name}有沒有開啟)"
        ;;
      *)
        info "        它是 Docker Desktop 放在 Windows 那邊的提示腳本,不是 docker。查不出 Docker Desktop 有沒有在執行,有兩種可能:"
        info "        Docker Desktop 沒在執行:請啟動它,等它啟動完成後再試"
        info "        這個發行版還沒開 WSL integration:請在 Docker Desktop 的 Settings → Resources → WSL integration 開啟這個發行版${name}"
        # 找得到 wsl.exe 卻查不出來時,新開的終端機可能就查得出來(原因見下面沒有 docker 的那一段)
        if type -P wsl.exe > /dev/null; then
          info "        (查不出來是因為 wsl.exe 在這個終端機執行失敗、或沒有回應;開一個新的終端機再執行一次 status,可能就分得出來)"
        fi
        ;;
    esac
  elif [[ -n "$1" && "$(readlink -f "$1" 2> /dev/null)" == */docker-desktop/* ]]; then
    # Docker Desktop 放進來的 docker 本身執行失敗
    info "        它是 Docker Desktop 提供的 docker,目前不能執行:請確認 Windows 上的 Docker Desktop 有在執行,等它啟動完成後再試"
  elif [[ -n "$1" ]]; then
    # 別的、壞掉的 docker 排在 PATH 前面(例如自己放的舊檔):叫人去裝 Docker Desktop 沒有用
    info "        它不是 Docker Desktop 的提示腳本:請先把它移走或修好,再執行一次 status"
    info "        (WSL 上的 docker 由 Windows 的 Docker Desktop 提供,這支工具不在 WSL 裡安裝 docker)"
  else
    info "        WSL 上的 docker 由 Windows 的 Docker Desktop 提供,這支工具不在 WSL 裡安裝 docker:"
    # 有裝 Docker Desktop 也會連提示腳本都找不到:它開著時開的終端機,是透過它的掛載看到提示腳本的,
    # 它結束、或關掉這個發行版的 integration 之後掛載就不在了。所以這裡也看它有沒有在執行
    docker_desktop_running
    case $? in
      0)
        info "        Docker Desktop 有在執行,但這個發行版還沒開 WSL integration。"
        info "        請在 Docker Desktop 的 Settings → Resources → WSL integration 開啟這個發行版${name}"
        ;;
      1)
        info "        Windows 上的 Docker Desktop 沒在執行。還沒安裝的話請先安裝。"
        info "        請啟動 Docker Desktop,等它啟動完成後再試(啟動後還是不行,再到它的 Settings → Resources →"
        info "        WSL integration 看這個發行版${name}有沒有開啟)"
        ;;
      *)
        info "        請在 Windows 安裝並啟動 Docker Desktop,再到 Settings → Resources → WSL integration 開啟這個發行版${name}"
        # 看不到 Windows 那邊的程式時(sudo、su - 會把 Windows 的資料夾從 PATH 拿掉,appendWindowsPath=false 也是),有裝也會落到這裡。
        # 看的是找不找得到 wsl.exe,不看 /mnt/ 開頭的資料夾:磁碟掛載的位置可以改
        if ! type -P wsl.exe > /dev/null; then
          info "        (這個 shell 看不到 Windows 那邊的程式,例如用 sudo、su - 執行時;Docker Desktop 有裝的話,"
          info "        請開一般的終端機、不加 sudo 再執行一次 status。/etc/wsl.conf 設了 appendWindowsPath=false 的話,"
          info "        一般的終端機也看不到,這支工具分不出 Docker Desktop 有沒有裝)"
        else
          # 找得到 wsl.exe 卻查不出來:同一個終端機裡它原本能用、後來每次都失敗的情況遇過,新開的終端機就正常
          info "        (查不出 Docker Desktop 有沒有在執行:wsl.exe 在這個終端機執行失敗、或沒有回應。Docker Desktop 有裝的話,"
          info "        請開一個新的終端機再執行一次 status)"
        fi
        ;;
    esac
  fi
}

# $1 = /etc/os-release 的 ID $2 = VERSION_ID。只接受 24.04 以上的 Ubuntu
os_supported() {
  [[ "$1" == ubuntu && "$2" =~ ^[0-9]+\.[0-9]+$ ]] && dpkg --compare-versions "$2" ge 24.04 2> /dev/null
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
}

# root 不用 sudo(精簡的環境可能沒裝);一般使用者要先確定拿得到 sudo
init_sudo() {
  if ((EUID == 0)); then
    SUDO=()
    return 0
  fi
  need sudo || return 1
  # 不用 sudo -v 檢查:雲主機的使用者常同時有「要密碼」和「免密碼」兩條規則,sudo -v 在這種情況仍會要密碼
  sudo -n true 2> /dev/null && return 0
  [[ -t 0 ]] && sudo true && return 0
  err "✗ 拿不到 sudo 權限(非互動環境要有免密碼的 sudo;互動環境請確認密碼)"
  return 1
}

# ══ 功能實作 ═══════════════════════════════════════════════

# ── status ────────────────────────────────────────────────

# docker compose 能不能用。能用:印版本那一行,回 0。不能用:回 1 並印出原因;什麼都沒印表示單純是沒裝 plugin。
# plugin 的檔案在、docker 卻用不了它時看起來就像沒裝,這時不能叫人去裝:帶出 docker 印的警告,或指出是哪個檔壞了
compose_state() {
  local out d cfg found="" extra=()
  if out=$(limit 10 docker compose version 2> /dev/null) && [[ -n "$out" ]]; then
    head -n 1 <<< "$out"
    return 0
  fi
  # docker 找 plugin 的位置,照它自己的順序。DOCKER_CONFIG 沒設時是 ~/.docker:寫成 ~ 而不是 $HOME,
  # HOME 沒設時 bash 會照帳號資料展開(docker 自己也是這樣找),set -u 也不會讓這裡中止
  cfg=${DOCKER_CONFIG-}
  [[ -n "$cfg" ]] || cfg=~/.docker
  # 最先看設定檔 config.json 的 cliPluginsExtraDirs 列的資料夾。沒有 jq,用 grep 取出那個陣列裡的字串。
  # 2> /dev/null 要寫在 < 前面:重導向由左到右處理,寫在後面的話,沒有 config.json 時 bash 自己的錯誤會先印出來
  mapfile -t extra < <(tr -d '\r\n' 2> /dev/null < "$cfg/config.json" |
    grep -o '"cliPluginsExtraDirs"[[:space:]]*:[[:space:]]*\[[^]]*\]' | grep -o '"[^"]*"' | sed '1d; s/"//g')
  for d in "${extra[@]}" "$cfg/cli-plugins" /usr/local/lib/docker/cli-plugins \
    /usr/local/libexec/docker/cli-plugins /usr/lib/docker/cli-plugins /usr/libexec/docker/cli-plugins; do
    if [[ -e "$d/docker-compose" ]]; then
      found="$d/docker-compose"
      break
    fi
  done
  [[ -n "$found" ]] || return 1
  out=$(limit 10 docker compose version 2>&1 > /dev/null | grep -m 1 -i -e warning -e 'permission denied' -e 'error')
  if [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  else
    printf '%s\n' "plugin 的檔案在 ${found},但 docker 用不了它(檔案壞了、架構不對,或沒有執行權限?)"
  fi
  return 1
}

# 在不在 docker 群組。$1 沒給 = 看這個行程現在的群組;給使用者名稱 = 看群組的設定(重新登入後才會生效的也算)。
# 用群組的數字 ID 比:id -nG 遇到沒有名稱的附加群組(容器裡常見)會回報失敗,判斷就跟著錯
in_docker_group() {
  local gid
  gid=$(getent group docker 2> /dev/null | cut -d: -f3)
  [[ -n "$gid" ]] || return 1
  # 不接管線給 grep -q:群組很多時前面的指令分幾次寫,grep 先結束的話它收到 SIGPIPE,pipefail 會把找到了當成沒找到
  [[ " $(id -G ${1:+"$1"} 2> /dev/null) " == *" ${gid} "* ]]
}

wrapper_body() {
  printf '%s\n' '#!/bin/bash' "$WRAPPER_MARK" 'exec docker compose "$@"'
}

# /usr/local/bin/docker-compose 是哪一種:none(沒有)、ours(這支工具寫的)、
# legacy(24.04 的 install_docker-compose.sh 寫的)、other(別的程式,例如獨立安裝的 compose)
wrapper_kind() {
  if [[ -L "$WRAPPER" ]]; then
    # 連結一律當成別的程式:照著寫的話,被改到的是連結指的那個檔
    echo other
  elif [[ ! -e "$WRAPPER" ]]; then
    echo none
  elif [[ ! -f "$WRAPPER" ]]; then
    echo other
  elif grep -q -x -F -- "$WRAPPER_MARK" "$WRAPPER" 2> /dev/null; then
    echo ours
  # 24.04 的 install_docker-compose.sh 寫的內容(換行是 CRLF、或結尾沒有換行的也算)。先看檔案大小,不超過 300 個位元組才比:
  # 大的檔(獨立安裝的 compose)不用讀;開頭一樣、後面被加了東西的檔也不會被當成舊腳本而換掉
  elif (($(stat -L -c %s "$WRAPPER" 2> /dev/null || echo 9999) <= 300)) &&
    [[ "$(tr -d ' \t\r\n\0' 2> /dev/null < "$WRAPPER")" == '#!/bin/bashdockercompose$@;' ]]; then
    echo legacy
  else
    echo other
  fi
}

# 有 docker 指令而且 daemon 連得到才回 0
# shellcheck disable=SC2120  # 參數由選單框架轉交;install 直接呼叫時不帶參數
cmd_status() {
  local path="" out msg errf other user broken="" dd=0 rc=0 ctx
  if (($# > 0)); then
    err "✗ status 不收參數"
    return 1
  fi
  say "▶ docker 狀況(這台:$(env_desc))"

  docker_cli
  case $? in
    0) path=$DOCKER_PATH ;;
    2)
      # 找得到、卻不能執行:以下當成沒有 docker,但要說出是哪個檔、它自己印了什麼
      broken=$DOCKER_PATH
      info "docker 指令:不能用(${broken}${DOCKER_SAID:+:${DOCKER_SAID}})"
      if ((DOCKER_NEEDTTY)); then
        info "        它要終端機(可能是包了 sudo 的包裝腳本):在終端機裡能用,但這支工具檢查時不給終端機;"
        # 已經在 docker 群組(剛加入、這次登入還沒生效的也算)就不必 sudo,不再拿「加入 docker 群組」當例子
        if in_docker_group || in_docker_group "$(id -un)"; then
          info "        已經加入 docker 群組,用 docker 不必 sudo:把包裝腳本裡的 sudo 拿掉就好"
        else
          info "        要讓工具用它,請讓它不必輸入密碼(例如把使用者加入 docker 群組,不用 sudo)"
        fi
      fi
      ;;
    3)
      broken=$DOCKER_PATH
      info "docker 指令:不能用(${broken}:10 秒沒有回應)"
      ;;
    *) info "docker 指令:沒有" ;;
  esac
  if [[ -z "$path" ]]; then
    if is_wsl; then
      wsl_docker_hint "$broken"
    elif ((DOCKER_NEEDTTY)); then
      # 上面已經說它在終端機裡能用:容器的提示(重新裝好、裝上 docker 指令)在這裡不對。
      # socket 沒掛的那一半也跟著不提
      :
    elif is_container && [[ -S /var/run/docker.sock && -n "$broken" ]]; then
      # 找得到、卻不能執行:不是「沒有」,要重新裝好
      info "        這裡是容器:宿主機的 docker socket 已經掛進來了,但容器裡的 docker 指令不能用。請改容器的設定把它重新裝好"
      info "        (docker-ce-cli 套件;devcontainer 可以用 docker-outside-of-docker feature),再重建容器"
    elif is_container && [[ -S /var/run/docker.sock ]]; then
      info "        這裡是容器:宿主機的 docker socket 已經掛進來了,只差 docker 指令。請改容器的設定把它裝上"
      info "        (docker-ce-cli 套件;devcontainer 可以用 docker-outside-of-docker feature),再重建容器"
    elif is_container; then
      info "        這裡是容器:容器裡不裝 docker 引擎。要用 docker,請改容器的設定,裝上 docker 指令並把宿主機的"
      info "        docker socket 掛進來(DooD;devcontainer 可以用 docker-outside-of-docker feature),再重建容器"
    fi
    rc=1
  else
    info "docker 指令:${path}(${DOCKER_SAID:-沒有印出版本})"
    if is_wsl; then
      # 開了 WSL integration 時,docker 是連到 /mnt/wsl/docker-desktop/… 的連結
      if [[ "$(readlink -f "$path" 2> /dev/null)" == */docker-desktop/* ]]; then
        dd=1
        info "        由 Windows 的 Docker Desktop 提供(WSL integration)"
      else
        info "        這個 docker 不是 Docker Desktop 提供的:WSL 上的 docker 應該由 Windows 的 Docker Desktop 提供"
        info "        (在它的設定裡開啟這個發行版的 WSL integration);這支工具不在 WSL 裡安裝 docker"
      fi
    fi
    errf=$(mktmp) || errf=/dev/null
    # 加上時間上限:socket 在、但另一端沒有回應時,docker info 會一直等。
    # 要看結束碼:只看有沒有輸出的話,印了東西卻失敗的 docker 會被說成連得到
    if out=$(limit 20 docker info --format '{{.ServerVersion}}' 2> "$errf") && [[ -n "$out" ]]; then
      if ! is_container; then
        info "daemon:連得到(server ${out})"
      elif pgrep -x dockerd > /dev/null 2>&1; then
        info "daemon:連得到(server ${out});這個容器裡有自己的 dockerd 在跑"
      else
        info "daemon:連得到(server ${out});這是宿主機的 daemon(DooD),不是容器自己的"
      fi
    else
      msg=$(grep -v -i '^warning' "$errf" 2> /dev/null | grep -m 1 .)
      # stderr 沒有東西時,看它印在 stdout 的第一行
      [[ -n "$msg" ]] || msg=$(grep -m 1 . <<< "$out")
      info "daemon:連不到(${msg:-沒有回應})"
      # docker 實際用的 context;DOCKER_HOST 有設時以它為準,不看 context。default 以外的才另外提示
      ctx=""
      [[ -n "${DOCKER_HOST-}" ]] || ctx=$(limit 10 docker context show 2> /dev/null) || ctx=""
      [[ "$ctx" == default ]] && ctx=""
      # 順序:context 不存在 → 容器裡沒有可用的 socket(這時 docker 回的也可能是 permission denied)→ 位置對、只是沒有權限
      # → DOCKER_HOST、context 指錯地方 → 其他。容器的兩句提示只在 docker 連的是預設的 socket 時才給
      if [[ "$msg" == *"context not found"* ]]; then
        info "        docker 要用的 context 不存在(環境變數 DOCKER_CONTEXT,或 ~/.docker/config.json 的 currentContext):"
        info "        用 docker context ls 看有哪些,docker context use default 換回預設的"
      elif [[ "$msg" == *"unix:///var/run/docker.sock"* ]] && is_container && [[ ! -S /var/run/docker.sock ]]; then
        info "        這裡是容器,而且 /var/run/docker.sock 不是可用的 socket:要用 docker,請改容器的設定,"
        info "        把宿主機的 docker socket 掛進來(DooD;devcontainer 可以用 docker-outside-of-docker feature),再重建容器"
      elif [[ "$msg" == *"permission denied"* ]] && in_docker_group; then
        info "        已經在 docker 群組裡、卻沒有權限:socket 不是 docker 群組可以寫的,請檢查它的擁有者與權限(ls -lL /var/run/docker.sock)"
      elif [[ "$msg" == *"permission denied"* ]] && in_docker_group "$(id -un)"; then
        # 群組的名單裡有、這次登入卻還沒有:剛被加進群組(install 剛做完,或 Docker Desktop 剛開了 WSL integration)
        if is_wsl; then
          # WSL 上每開一個終端機就是重新登入一次,拿得到新的群組;
          # 從原本的終端機、或加群組之前就開著的程式裡開出來的拿不到
          info "        已經加入 docker 群組,但這個終端機還沒生效:開一個新的終端機(重新登入一次)再試;或先用 sudo 執行。"
          info "        從這個終端機、或加群組之前就開著的程式(例如 VS Code、tmux)裡開出來的都還沒生效;"
          info "        還是不行就在 Windows 執行 wsl --terminate ${WSL_DISTRO_NAME:-<發行版名稱>}(這個發行版裡的程式會全部關掉;Docker Desktop 可能要幾分鐘才重新接上)"
        else
          info "        已經加入 docker 群組,但這次登入還沒生效:重新登入後再試,或先用 sudo 執行"
        fi
      elif [[ "$msg" == *"permission denied"* ]] && is_wsl; then
        # WSL 上加進群組之後,開一個新的終端機就生效
        info "        權限不足:把使用者加入 docker 群組,再開一個新的終端機;或用 sudo 執行"
      elif [[ "$msg" == *"permission denied"* ]]; then
        info "        權限不足:把使用者加入 docker 群組後重新登入,或用 sudo 執行"
      elif [[ -n "${DOCKER_HOST-}" ]]; then
        info "        docker 是照環境變數 DOCKER_HOST(${DOCKER_HOST})去連的:請確認那個位置對不對、連不連得到"
      elif [[ -n "$ctx" ]]; then
        info "        docker 是照 context ${ctx} 去連的(環境變數 DOCKER_CONTEXT,或 ~/.docker/config.json 的 currentContext):"
        info "        請確認它指的位置(docker context inspect ${ctx})對不對、連不連得到;docker context use default 換回預設的"
      elif is_container && [[ -S /var/run/docker.sock && "$msg" != "Error response from daemon"* &&
        "$msg" != "request returned "* && "$msg" != "error reading JSON"* ]]; then
        # 看 socket 在不在,不看訊息:沒有回應時訊息是空的。另一端有回應、回的是錯誤的三種開頭要排除:
        # 那不是沒有回應,daemon 那一行已經說了原因
        info "        這裡是容器:docker socket 在,但另一端沒有回應,請確認宿主機的 docker 有在執行、socket 掛對了"
      elif ((dd)); then
        # Docker Desktop 退出、或這個發行版的 WSL integration 被關掉之後,docker 的連結與 socket 有時會留著,就是這裡:
        # docker 指令在、daemon 連不到。不另外檢測是哪一種,兩件事都請使用者確認
        info "        daemon 在 Windows 的 Docker Desktop 那一端:請確認 Docker Desktop 有在執行,以及它的"
        info "        Settings → Resources → WSL integration 有開啟這個發行版${WSL_DISTRO_NAME:+(${WSL_DISTRO_NAME})}"
      elif has_systemd; then
        info "        可以用 sudo systemctl status docker 看 docker 服務的狀況"
      fi
      rc=1
    fi
    [[ "$errf" == /dev/null ]] || rm -f "$errf"
    if out=$(compose_state); then
      info "docker compose:${out}"
    elif [[ -n "$out" ]]; then
      info "docker compose:不能用(${out})"
    else
      info "docker compose:沒有(沒有裝 compose plugin)"
    fi
  fi

  case "$(wrapper_kind)" in
    ours) info "docker-compose:${WRAPPER}(本工具的轉呼叫腳本)" ;;
    legacy) info "docker-compose:${WRAPPER}(24.04 的舊轉呼叫腳本;執行 ${SELF} docker-compose 可以換成新的)" ;;
    other)
      if [[ -L "$WRAPPER" && ! -e "$WRAPPER" ]]; then
        info "docker-compose:${WRAPPER}(其他程式:一個壞掉的連結,指向 $(readlink "$WRAPPER"))"
      else
        info "docker-compose:${WRAPPER}(其他程式,不是轉呼叫腳本)"
      fi
      ;;
    *)
      other=$(type -P docker-compose)
      if [[ -n "$other" ]] && ! limit 10 "$other" version > /dev/null 2>&1; then
        # 例如 WSL 上 Docker Desktop 的提示腳本:找得到,卻不是能用的 docker-compose
        info "docker-compose:${other}(不能用)"
      elif [[ -n "$other" ]] && is_wsl && [[ "$(readlink -f "$other" 2> /dev/null)" == */docker-desktop/* ]]; then
        # WSL integration 開著時,Docker Desktop 建的 /usr/bin/docker-compose 是連到它那邊的連結。
        # 只在 WSL 上這樣標:別的機器上路徑剛好有 docker-desktop(例如 Linux 版的 Docker Desktop)不是 Windows 的
        info "docker-compose:${other}(由 Windows 的 Docker Desktop 提供)"
      elif [[ -n "$other" ]]; then
        info "docker-compose:${other}(獨立安裝的,不是轉呼叫腳本)"
      else
        info "docker-compose:沒有"
      fi
      ;;
  esac

  user=$(id -un)
  if ((EUID == 0)); then
    info "docker 群組:目前是 root,不需要"
  elif ! getent group docker > /dev/null 2>&1; then
    info "docker 群組:這台沒有 docker 群組"
  elif in_docker_group; then
    info "docker 群組:${user} 在 docker 群組"
  elif in_docker_group "$user"; then
    if is_wsl; then
      # WSL 上開一個新的終端機就生效,和上面 daemon 的提示一致
      info "docker 群組:${user} 已加入 docker 群組,開一個新的終端機後生效"
    else
      info "docker 群組:${user} 已加入 docker 群組,重新登入後生效"
    fi
  elif is_wsl; then
    info "docker 群組:${user} 不在 docker 群組(sudo usermod -aG docker ${user},再開一個新的終端機)"
  else
    info "docker 群組:${user} 不在 docker 群組(sudo usermod -aG docker ${user},再重新登入)"
  fi

  # 這台有 systemd、也有 docker.service 才查;DooD 與 Docker Desktop 的 daemon 不在這台,沒有服務可查
  if ! has_systemd; then
    info "docker 服務:這台沒有 systemd,沒有服務可查"
  elif grep -q '^docker\.service' < <(systemctl list-unit-files --no-legend docker.service 2> /dev/null); then
    info "docker 服務:$(systemctl is-active docker 2>&1)、$(systemctl is-enabled docker 2>&1)"
  elif [[ -n "$path" ]]; then
    info "docker 服務:這台沒有 docker.service(docker 的 daemon 不是由它提供的)"
  else
    info "docker 服務:這台沒有 docker.service"
  fi
  return "$rc"
}

# ── install ───────────────────────────────────────────────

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

# 指向 Docker 套件庫的來源檔(一行一個);不看檔名:24.04 的腳本寫的是 docker.list。用 sudo 去讀:來源檔可能只有 root 讀得到,
# 讀不到就當成沒有、再加一個的話,同一個套件庫會有兩個檔各配不同的金鑰,apt 整個不能用
docker_source_files() {
  "${SUDO[@]}" grep -lsE '^[^#]*download\.docker\.com/linux/ubuntu' \
    /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources
}

pkg_installed() {
  [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2> /dev/null)" == installed ]]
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

# 印出這次執行期間 /etc 底下新產生的 .dpkg-dist、.ucf-dist(套件帶了新版設定檔、這台的那個檔被改過,所以保留現有的),一行一個。
# $1 = 開始的時間(epoch 秒)。比的是 ctime:dpkg 解出來的檔,mtime 是套件打包的時間,不是現在
kept_conffiles() {
  "${SUDO[@]}" find /etc \( -name '*.dpkg-dist' -o -name '*.ucf-dist' \) -newerct "@$1" 2> /dev/null | sort
}

# 真正動手安裝的部分;前面的條件都過了才進來。照 Docker 官方文件的做法:
# https://docs.docker.com/engine/install/ubuntu/
install_docker() {
  local codename arch tmp user code cand files
  local src=/etc/apt/sources.list.d/docker.sources key=/etc/apt/keyrings/docker.asc

  step "安裝前的檢查"
  # 先確定連得到 Docker 的站再動系統。沒有 curl 時用 bash 自己開一條 TCP 連線試
  if [[ -n "$(type -P curl)" ]]; then
    curl -s --connect-timeout 10 --max-time 20 -o /dev/null https://download.docker.com
  else
    timeout 15 bash -c 'exec 3<> /dev/tcp/download.docker.com/443' 2> /dev/null
  fi || {
    err "✗ 連不到 download.docker.com:請確認這台機器連得上網路再執行"
    return 1
  }
  if [[ -z "$(type -P curl)" ]]; then
    # 下面要用 curl 查 Docker 的套件庫、抓金鑰;這是唯一一個排在「不安裝」的判斷前面的改動
    apt_update
    if ! apt_get -y install ca-certificates curl; then
      err "✗ 裝不了 curl(apt-get install ca-certificates curl 失敗,原因在上面 apt 的訊息裡)"
      return 1
    fi
  fi
  # shellcheck disable=SC1091
  codename=$(. /etc/os-release && printf '%s' "${UBUNTU_CODENAME:-${VERSION_CODENAME-}}")
  arch=$(dpkg --print-architecture)
  # 先確定 Docker 的套件庫有這個 Ubuntu 版本才寫來源檔:
  # 寫了一個不存在的版本,之後每次 apt-get update 都會失敗
  code=$(curl -s -I -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 20 \
    "https://download.docker.com/linux/ubuntu/dists/${codename:-unknown}/Release")
  case "$code" in
    200) ;;
    403 | 404)
      err "✗ Docker 的套件庫還沒有這個 Ubuntu 版本(代號 ${codename:-(未知)}):沒有寫 apt 來源,也沒有安裝"
      err "  可以到 https://download.docker.com/linux/ubuntu/dists/ 看目前支援哪些版本"
      return 1
      ;;
    *)
      err "✗ 查不到 Docker 的套件庫有沒有這個 Ubuntu 版本(HTTP 狀態:${code:-沒有回應}):網路不穩?請稍後再試"
      return 1
      ;;
  esac
  ok "Ubuntu ${codename}(${arch}),Docker 的套件庫有這個版本"

  step "Docker 的 apt 來源"
  files=$(docker_source_files | tr '\n' ' ')
  if [[ -n "$files" ]]; then
    # 來源已經有了:不用下載金鑰,所以也不必先裝 ca-certificates、curl。
    # 這個來源若不能用,下面「找不找得到 docker-ce」那一步就會停,到那裡為止沒有裝或升級任何套件
    info "已經有指向 download.docker.com 的來源,不重加:${files}"
  else
    apt_update || info "! apt-get update 失敗,繼續安裝"
    if ! apt_get -y install ca-certificates curl; then
      err "✗ apt-get install ca-certificates curl 失敗(原因在上面 apt 的訊息裡)"
      return 1
    fi
    tmp=$(mktmp) || {
      err "✗ 建不出暫存檔"
      return 1
    }
    if ! curl -fsSL --connect-timeout 10 --max-time 60 -o "$tmp" https://download.docker.com/linux/ubuntu/gpg ||
      [[ ! -s "$tmp" ]]; then
      rm -f "$tmp"
      err "✗ 下載 Docker 的套件金鑰失敗(https://download.docker.com/linux/ubuntu/gpg)"
      return 1
    fi
    if ! run "${SUDO[@]}" install -m 0755 -d /etc/apt/keyrings ||
      ! run "${SUDO[@]}" install -m 0644 "$tmp" "$key" ||
      ! printf 'Types: deb\nURIs: https://download.docker.com/linux/ubuntu\nSuites: %s\nComponents: stable\nArchitectures: %s\nSigned-By: %s\n' \
        "$codename" "$arch" "$key" | install_file 0644 "$src"; then
      rm -f "$tmp"
      err "✗ 寫不進 ${key} 或 ${src}"
      return 1
    fi
    rm -f "$tmp"
    ok "已寫入 ${src}"
  fi
  # 這一次 update 就算回報失敗也先不停:別的套件庫壞掉不該讓 docker 裝不成。
  # 要緊的是 apt 找不找得到 docker-ce
  apt_update || info "! apt-get update 沒有完全成功(別的套件庫有問題?),繼續確認找不找得到 docker 的套件"
  # LC_ALL=C:語系是 zh_TW 時 apt 把「Candidate:」印成中文,不固定成英文就會被誤判成找不到
  # 用 sudo 問:來源檔只有 root 讀得到時,一般使用者執行 apt-cache 會讀不到而問不出結果
  # 名稱後面接這台的架構:來源寫死別的架構時(24.04 的 install_docker.sh 寫 arch=amd64),apt 照樣抓那個架構的清單,
  # 只給名稱會找到「docker-ce:amd64」,整機升級完才在安裝時失敗
  cand=$("${SUDO[@]}" env LC_ALL=C apt-cache policy "docker-ce:${arch}" 2> /dev/null | awk '/Candidate:/ { print $2 }')
  if [[ -z "$cand" || "$cand" == "(none)" ]]; then
    err "✗ apt 找不到 docker-ce:Docker 的 apt 來源沒有生效(來源被停用、只開給別的架構、金鑰不見或不對,或上面的 apt-get update 失敗;這台是 ${arch})"
    err "  請檢查這些來源檔與它們指定的金鑰:$(docker_source_files | tr '\n' ' ')"
    return 1
  fi

  # 同 24.04:裝 docker 之前先把整台升級一次。排在確認「找得到 docker-ce」之後,
  # 來源有問題時就不會白白升級完整台才失敗
  step "apt upgrade"
  apt_get -y upgrade || info "! apt-get upgrade 失敗,繼續安裝"

  step "安裝 docker-ce、buildx、compose plugin"
  if ! apt_get -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; then
    err "✗ apt-get install docker-ce … 失敗(原因在上面 apt 的訊息裡)"
    return 1
  fi

  step "啟動 docker 服務"
  if ! run "${SUDO[@]}" systemctl enable --now docker; then
    err "✗ systemctl enable --now docker 失敗:sudo systemctl status docker 可以看原因"
    return 1
  fi

  step "驗證(docker run hello-world)"
  if ! run "${SUDO[@]}" docker run --rm hello-world; then
    err "✗ docker run hello-world 失敗(原因在上面的訊息裡):套件裝好了,但不是抓不到映像(連不到 Docker Hub),就是 daemon 沒有正常運作"
    err "  daemon 的狀況可以用 sudo systemctl status docker、sudo journalctl -u docker 看"
    return 1
  fi
  ok "hello-world 執行成功"

  step "docker 群組"
  if ((EUID != 0)); then
    user=$(id -un)
    if run "${SUDO[@]}" usermod -aG docker "$user"; then
      ok "已把 ${user} 加入 docker 群組:重新登入後,不用 sudo 就能執行 docker"
    else
      info "! 沒能把 ${user} 加入 docker 群組(sudo usermod -aG docker ${user}),docker 仍可用 sudo 執行"
    fi
  else
    user="${SUDO_USER-}"
    if [[ -z "$user" || "$user" == root ]]; then user="<使用者>"; fi
    info "目前是 root,沒有把任何使用者加入 docker 群組。要讓一般使用者不用 sudo 就能執行 docker,執行下面這一行,再讓他重新登入:"
    info "sudo usermod -aG docker ${user}"
  fi

  step "apt full-upgrade / autoremove / clean"
  apt_get -y full-upgrade || info "! apt-get full-upgrade 失敗"
  apt_get -y autoremove || info "! apt-get autoremove 失敗"
  apt_wait -y autoclean || info "! apt-get autoclean 失敗"
  apt_wait clean || info "! apt-get clean 失敗"

  say ""
  ok "docker 安裝完成:$(docker --version 2> /dev/null | head -n 1)"
}

cmd_install() {
  local rc p hit start f
  local -a conflicts=()
  if (($# > 0)); then
    err "✗ install 不收參數"
    return 1
  fi
  # 第一原則:WSL 裡一定不安裝 docker,不管這個發行版現在有沒有 docker 指令。
  # WSL 的 docker 由 Windows 的 Docker Desktop 提供;是哪一種情況交給 status 去分辨
  if is_wsl; then
    # 這句話要適用所有情況(integration 開了沒、Docker Desktop 裝了沒),所以不在這裡叫人去開什麼
    err "✗ WSL 上不安裝 docker:WSL 的 docker 由 Windows 的 Docker Desktop 提供(透過它的 WSL integration)"
    err "  這個發行版目前的狀況與下一步,請執行:${SELF} status"
    return 1
  fi
  docker_cli
  case $? in
    0)
      say "✓ 這台已經有 docker 指令,不安裝。目前的狀況:"
      say ""
      # shellcheck disable=SC2119
      cmd_status
      return $?
      ;;
    2 | 3)
      # 照裝的話,裝好的 docker 也可能被排在 PATH 前面的這一個蓋過去
      err "✗ PATH 上的 docker(${DOCKER_PATH})不能執行:請先把它移走或修好,再重跑"
      err "  目前的狀況請執行:${SELF} status"
      return 1
      ;;
  esac
  if is_container; then
    err "✗ 這裡是容器:容器裡不安裝 docker 引擎"
    err "  要在容器裡用 docker,請改容器的設定,把宿主機的 docker socket 掛進來(DooD;"
    err "  devcontainer 可以用 docker-outside-of-docker feature),再重建容器"
    return 1
  fi
  if ! has_systemd; then
    err "✗ 這台沒有 systemd(沒有 /run/systemd/system),dockerd 起不來,不安裝"
    return 1
  fi
  check_os || return 1
  need apt-get dpkg || return 1
  # Ubuntu 自己的 docker、containerd、runc 套件和 Docker 官方的互相衝突,照裝的話 apt 會默默把它們移除;有人是直接用 containerd 的
  # (例如 k8s),所以先停下來讓使用者自己決定要不要換。清單照 Docker 官方安裝文件「Uninstall old versions」那一節列的
  for p in docker.io docker-doc docker-compose docker-compose-v2 docker-buildx podman-docker containerd runc; do
    if pkg_installed "$p"; then conflicts+=("$p"); fi
  done
  if ((${#conflicts[@]} > 0)); then
    err "✗ 這台裝了 Docker 官方文件要求先移除的套件:${conflicts[*]}"
    hit=""
    for p in "${conflicts[@]}"; do
      case "$p" in containerd | runc | docker.io) hit="${hit:+${hit}、}${p}" ;; esac
    done
    if [[ -n "$hit" ]]; then
      err "  其中 ${hit} 和 docker-ce 衝突,照裝的話會被 apt 直接移除,所以先停在這裡。"
    fi
    err "  確定要換成官方套件的話,先自行執行下面這一行,再重跑:"
    err "  sudo apt-get remove ${conflicts[*]}"
    return 1
  fi
  # 到這裡,這台本身的檢查都過了,還沒拿 sudo、也還沒動這台機器。回答 y 之後仍可能因為 sudo、網路、
  # Docker 的套件庫而停下,那些都還沒動系統。命令列直接下 install 的不問
  if ((FROM_MENU)); then
    info "即將安裝 docker,會做這些事:"
    info "  整機的 apt 升級(upgrade、full-upgrade、autoremove)"
    info "  加入 Docker 的 apt 來源、安裝 docker-ce 等 5 個套件"
    # 加入 docker 群組等同給了 root 的權限,回答之前要讓人知道;root 執行時不加任何人
    if ((EUID != 0)); then
      info "  啟動 docker 服務並設成開機啟動、跑 hello-world 驗證(從 Docker Hub 下載)、把 $(id -un) 加入 docker 群組"
    else
      info "  啟動 docker 服務並設成開機啟動、跑 hello-world 驗證(從 Docker Hub 下載)"
    fi
    if ! confirm "   要開始嗎?"; then
      info "已取消,沒有動這台機器"
      return 0
    fi
  fi
  init_sudo || return 1

  # 檔名帶 PID:只到秒的話,同一秒內另一個使用者再跑一次會撞名,而 /tmp 不讓人寫別人建的檔
  LOG_FILE="/tmp/${SCRIPT_NAME}.$(date -u +%Y%m%d%H%M%S).$$.log"
  # 真的寫一行進去才算數:磁碟滿的時候,只建空檔會成功
  if ! printf '# %s %s\n' "$SCRIPT_NAME" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$LOG_FILE"; then
    echo "✗ 寫不進 log 檔(/tmp 滿了、或不能寫?):${LOG_FILE}" >&2
    LOG_FILE=""
    return 1
  fi
  # 選單裡再選一次 install 是另一份 log:停住的 apt 要在這一次再說明一次,不然這一份 log 與畫面都看不到原因
  APT_STOPPED_TOLD=""
  trap 'on_signal INT 130' INT
  trap 'on_signal TERM 143' TERM
  trap 'on_signal HUP 129' HUP
  ensure_sbin_path
  say "▶ 安裝 docker(這台:$(env_desc);使用者:$(id -un))"
  start=$(date +%s)
  install_docker
  rc=$?
  # 安裝失敗也要列:整機升級排在前面,設定檔可能已經被保留了
  while IFS= read -r f; do
    info "! 套件帶了新版設定檔,這台改過所以保留原本的,新版在:${f}"
  done < <(kept_conffiles "$start")
  trap - INT TERM HUP
  say "   log:${LOG_FILE}"
  LOG_FILE=""
  return "$rc"
}

# ── docker-compose 轉呼叫腳本 ──────────────────────────────
# 舊式的 docker-compose(有連字號)已經被 docker compose(plugin)取代;
# 這個轉呼叫腳本讓還在用舊名稱的腳本照樣能跑

cmd_docker_compose() {
  local tmp rc out
  if (($# > 0)); then
    err "✗ docker-compose 不收參數"
    return 1
  fi
  docker_cli
  rc=$?
  if ((rc >= 2)) && ! is_wsl; then
    # 找得到、卻不能執行:和 install 的說法一致。叫人去安裝的話,install 會拒絕,使用者被帶著兜圈子
    err "✗ PATH 上的 docker(${DOCKER_PATH})不能執行:請先把它移走或修好,再重跑"
    err "  目前的狀況請執行:${SELF} status"
    return 1
  fi
  if ((rc != 0)); then
    if is_wsl; then
      err "✗ 這台沒有能用的 docker 指令:WSL 上的 docker 由 Windows 的 Docker Desktop 提供,目前的狀況請執行 ${SELF} status"
    else
      err "✗ 這台沒有 docker 指令:先安裝 docker(${SELF} install);在容器裡則要先接上宿主機的 docker(DooD)"
    fi
    return 1
  fi
  if ! out=$(compose_state); then
    if [[ -n "$out" ]]; then
      err "✗ docker compose 不能用:${out}"
      err "  轉呼叫腳本要靠 docker compose:先排除上面這個問題再重跑"
    else
      err "✗ docker compose 不能用(沒有 compose plugin),轉呼叫腳本要靠它:Ubuntu 上請裝 docker-compose-plugin 套件"
    fi
    return 1
  fi
  case "$(wrapper_kind)" in
    other)
      # 那個位置的東西本身就是能用的 docker-compose(例如獨立安裝的 compose)時,目的已經達到
      if out=$(limit 10 "$WRAPPER" version 2> /dev/null) && [[ -n "$out" ]]; then
        say "✓ ${WRAPPER} 已經是可以用的 docker-compose(不是轉呼叫腳本),不覆蓋"
        info "$(head -n 1 <<< "$out")"
        return 0
      fi
      # 不給終端機、10 秒內沒有成功印出版本:壞掉的連結、別的程式、資料夾,也可能是在終端機裡才能用的(例如包了 sudo、要密碼的)。
      # 分不出是哪一種,所以只說看到的事,不說它不能當 docker-compose 用
      err "✗ ${WRAPPER} 已經是別的東西,不覆蓋:不給終端機時,它的 version 10 秒內沒有成功印出版本"
      err "  (可能是壞掉的連結、別的程式,或在終端機裡才能用的包裝腳本);要換成轉呼叫腳本,請先自行把它移走"
      return 1
      ;;
    ours)
      # 內容、擁有者、權限都對才算最新:只比內容的話,被改成不能執行的腳本也會被當成沒問題
      if cmp -s <(wrapper_body) "$WRAPPER" && [[ "$(stat -c '%U:%G %a' "$WRAPPER" 2> /dev/null)" == "root:root 755" ]]; then
        ok "${WRAPPER} 已經是最新的轉呼叫腳本"
        info "$(limit 10 "$WRAPPER" version 2> /dev/null | head -n 1)"
        return 0
      fi
      ;;
    none)
      # 同 24.04:/usr/bin 已經有 docker-compose(apt 裝的或獨立安裝的)就不需要轉呼叫腳本。
      # 只看系統的位置:使用者自己家目錄裡的那一份,別的使用者與 sudo 都用不到
      if [[ -x /usr/bin/docker-compose ]]; then
        say "✓ 這台已經有 /usr/bin/docker-compose,不需要轉呼叫腳本"
        out=$(limit 10 /usr/bin/docker-compose version 2> /dev/null | head -n 1)
        if [[ -n "$out" ]]; then info "$out"; else info "(它的 version 沒有印出東西,可能不能用;這支工具不動它)"; fi
        return 0
      fi
      ;;
  esac
  init_sudo || return 1
  tmp=$(mktmp) || {
    err "✗ 建不出暫存檔"
    return 1
  }
  # 用 install 整個換掉(不是寫進既有的檔):擁有者與權限一次到位
  wrapper_body > "$tmp" && "${SUDO[@]}" install -o root -g root -m 0755 "$tmp" "$WRAPPER"
  rc=$?
  rm -f "$tmp"
  if ((rc != 0)); then
    err "✗ 寫不進 ${WRAPPER}"
    return 1
  fi
  ok "已安裝轉呼叫腳本 ${WRAPPER}"
  info "$(limit 10 "$WRAPPER" version 2> /dev/null | head -n 1)"
}

# ══ 選單框架(新增功能通常不需要動以下內容)════════════════

# y/N 確認:只有回答 y 或 Y 才算是;直接按 Enter、讀不到輸入(Ctrl-D)都算否
confirm() {
  local ans
  read -r -p "$1 [y/N] " ans || {
    echo >&2
    return 1
  }
  [[ "$ans" == y || "$ans" == Y ]]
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

list_commands() {
  local entry
  for entry in "${COMMANDS[@]}"; do
    printf '    %-16s %s\n' "${entry%%|*}" "${entry#*|}"
  done
}

run_command() {
  local name="$1" fn
  shift
  fn="cmd_${name//-/_}"
  if ! declare -F "$fn" > /dev/null; then
    echo "✗ 未知功能:${name}" >&2
    echo "  可用功能:" >&2
    list_commands >&2
    return 1
  fi
  "$fn" "$@"
}

show_usage() {
  echo "用法:${SELF} [功能名]"
  echo "  可用功能:"
  list_commands
}

show_menu() {
  local i=1 entry
  echo
  echo "  docker tools(這台:$(env_desc))"
  echo
  for entry in "${COMMANDS[@]}"; do
    printf '   %d) %-16s %s\n' "$i" "${entry%%|*}" "${entry#*|}"
    i=$((i + 1))
  done
  printf '   q) quit!\n\n'
}

main() {
  # 這次執行的暫存檔都放進一個資料夾,不管怎麼結束(含被中斷)都刪掉;建不出來時照樣往下做,mktmp 直接在同一個位置建檔
  WORK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/dockerTools.tmp.XXXXXX" 2> /dev/null) && trap 'rm -rf "$WORK_TMP"' EXIT
  if [[ "${1-}" == -h || "${1-}" == --help ]]; then
    show_usage
    return 0
  fi
  if (($# > 0)); then
    run_command "$@"
    return $?
  fi

  # 非互動環境(被管線或 cron 呼叫)不開選單,否則會空轉
  if [[ ! -t 0 ]]; then
    show_usage >&2
    return 1
  fi

  local choice idx
  local -a parts
  FROM_MENU=1
  while :; do
    show_menu
    read -r -p "   選擇 > " choice || {
      echo
      return 0
    }
    read -r -a parts <<< "$choice" # 分詞,讓輸入功能名的寫法也能用
    case "${parts[0]-}" in
      q | Q | quit | exit)
        echo
        return 0
        ;;
      "") continue ;;
      *[!0-9]*)
        echo
        run_command "${parts[@]}" || true
        ;;
      ??????*)
        # 位數太多的數字會讓 bash 的整數運算溢位,繞回來變成某個選項
        echo "   ✗ 請輸入 1 ~ ${#COMMANDS[@]} / q=quit" >&2
        ;;
      *)
        idx=$((10#${parts[0]})) # 0 開頭(08、09)別被當成八進位
        if ((idx >= 1 && idx <= ${#COMMANDS[@]})) && ((${#parts[@]} > 1)); then
          echo "   ✗ 用數字選功能時後面不能接別的字:只輸入 ${idx} 或 ${COMMANDS[idx - 1]%%|*}" >&2
        elif ((idx >= 1 && idx <= ${#COMMANDS[@]})); then
          echo
          run_command "${COMMANDS[idx - 1]%%|*}" || true
        else
          echo "   ✗ 請輸入 1 ~ ${#COMMANDS[@]} / q=quit" >&2
        fi
        ;;
    esac
    echo
  done
}

# 直接執行才進入 main;被 source(測試載入函式)時不執行
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
