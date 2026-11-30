#!/bin/sh
# ============================================================
# 小爱音箱 MDZ-25-DA · 三音源音乐播放脚本
# 运行位置：音箱 /data/music.sh（ash / BusyBox）
# 依赖：curl、jsonfilter（或 python3）、ubus
#
# 两条音源线路（按优先级自动降级）：
#   [0] kuwo     酷我（免登录免签名，正版曲库，取链走服务端签名）
#   [1] native   小爱内置音乐（mibrain ai_service 交还原生）
#
# 特性：
#   - 失败自动切换：当前源不可用时，按优先级依次尝试下一源
#   - 网页手动锁定：MUSIC_SOURCE=kuwo|native|auto
#   - 整列表连续播放：search+playlist 循环播放，404 自动跳过
#
# 用法：
#   sh music.sh search <关键词>            # 搜索并列出结果（写队列）
#   sh music.sh play <关键词>              # 搜索并播放第一首
#   sh music.sh playlist <关键词> [loop]   # 连续播放整个列表 loop=1循环
#   sh music.sh resume                     # 从当前队列继续播下一首
#   sh music.sh id <歌曲ID>                # 按 ID 直接播放（内部接口）
#   sh music.sh pause | next | prev | stop | status
#   sh music.sh fallback <关键词>          # 强制交还原生小爱
#   sh music.sh probe                      # 自检两条音源可用性
# ============================================================

CONFIG="${MUSIC_CONFIG:-/data/music.env}"
[ -f "$CONFIG" ] && . "$CONFIG"

# ---------- 默认值（可被 music.env 覆盖）----------
SOURCE_ORDER="${SOURCE_ORDER:-kuwo native}"          # 自动降级顺序
MUSIC_SOURCE="${MUSIC_SOURCE:-auto}"                 # auto 或锁定某源
# 兼容旧配置：netease / lan 已下线
#   ① 锁定到已下线的源 → 回落 auto，否则一个源都匹配不到
case "$MUSIC_SOURCE" in
  netease|lan) MUSIC_SOURCE=auto ;;
esac
#   ② 降级顺序里残留的已下线项 → 过滤掉
_ORDER=""
for _src in $SOURCE_ORDER; do
  case "$_src" in kuwo|native) _ORDER="$_ORDER $_src" ;; esac
done
[ -n "$_ORDER" ] && SOURCE_ORDER=$(printf '%s' "$_ORDER" | sed 's/^ //')
unset _ORDER _src

# ---- 音源 0：酷我（免登录、免签名、正版曲库最全，周杰伦等独家都在）----
# 依据 SP-music 的 KuwoSource.kt：搜索走明文 searchMusicBykeyWord，
# 取链走 mobi.s?type=convert_url_with_sign（服务端签名，客户端零计算）。
KUWO_SEARCH_API="https://www.kuwo.cn/search/searchMusicBykeyWord"
KUWO_PLAY_API="https://mobi.kuwo.cn/mobi.s"
KUWO_BANG_API="http://kbangserver.kuwo.cn/ksong.s"
KUWO_UA="${KUWO_UA:-Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120.0 Safari/537.36}"
KUWO_REFERER="https://www.kuwo.cn/"
KUWO_BR="${KUWO_BR:-320kmp3}"
KUWO_CHARTS="${KUWO_CHARTS:-16:热歌榜 17:新歌榜 22:欧美榜 23:日韩榜 26:经典榜 1:中国歌曲排行榜 12:美国Billboard 13:英国UK榜 14:韩国Mnet 15:日本Oricon}"
ONLINE_LIMIT="${ONLINE_LIMIT:-40}"                      # 每个榜单列表入队曲数
# 分类白名单：不在表里的分类不猜，直接当歌名搜（避免"流行"被当成歌名）
CATEGORY_LIST="华语 欧美 日语 韩语 粤语 流行 摇滚 民谣 电子 说唱 轻音乐 爵士 古典 R&B/Soul 古风 金属 清晨 夜晚 学习 工作 午休 驾车 运动 旅行 怀旧 清新 浪漫 伤感 治愈 放松 孤独 快乐 影视原声 动漫 游戏 网络歌曲 经典 翻唱 吉他 钢琴 器乐"
PLAYER_TYPE="${PLAYER_TYPE:-1}"                       # player_play_url 的 type，需实机确认 1/3
SEARCH_LIMIT="${SEARCH_LIMIT:-20}"
QUEUE_FILE="/tmp/music_queue"                          # 当前播放队列 id|name|artist
CACHE_DIR="/tmp/music_cache"
mkdir -p "$CACHE_DIR" 2>/dev/null

log(){ echo "[music] $*" >&2; }

# ---------- 通用：JSON 取歌曲列表，输出 id|name|artist ----------

# ============================================================
# 音源 0：酷我音乐（主力）
#   搜索：GET www.kuwo.cn/search/searchMusicBykeyWord  明文，无签名无 cookie
#   取链：GET mobi.kuwo.cn/mobi.s?type=convert_url_with_sign  服务端签名
#   榜单：GET kbangserver.kuwo.cn/ksong.s  免登录
#   队列里的 id 统一带 MUSIC_ 前缀（酷我），取链走服务端签名接口
# ============================================================

# 解析酷我搜索/榜单 JSON：输出 MUSIC_<rid>|歌名|歌手
# bitSwitch=0 表示版权不可播，直接丢弃（避免入队后疯狂跳歌）
kuwo_json_songs(){
  local f="$1" limit="${2:-20}" path="${3:-abslist}" i=0 rid name artist bit n=0
  while [ "$i" -lt "$limit" ]; do
    rid=$(jsonfilter -i "$f" -e "@.$path[$i].MUSICRID" 2>/dev/null)
    [ -z "$rid" ] && break
    bit=$(jsonfilter -i "$f" -e "@.$path[$i].bitSwitch" 2>/dev/null)
    if [ "$bit" != "0" ]; then
      name=$(jsonfilter -i "$f" -e "@.$path[$i].SONGNAME" 2>/dev/null)
      artist=$(jsonfilter -i "$f" -e "@.$path[$i].ARTIST" 2>/dev/null)
      printf '%s|%s|%s\n' "$rid" "$name" "$artist"
      n=$((n+1))
    fi
    i=$((i+1))
  done
  [ "$n" -gt 0 ]
}

kuwo_search(){
  local kw="$1" out="$CACHE_DIR/kuwo_search.json"
  curl -sSL --max-time 20 -A "$KUWO_UA" -e "$KUWO_REFERER" -G \
    "$KUWO_SEARCH_API?vipver=1&client=kt&ft=music&cluster=0&strategy=2012&encoding=utf8&rformat=json&mobi=1&issubtitle=1&show_copyright_off=1&pn=0&rn=$SEARCH_LIMIT" \
    --data-urlencode "all=$kw" -o "$out" 2>/dev/null || return 1
  [ -s "$out" ] || return 1
  kuwo_json_songs "$out" "$SEARCH_LIMIT"
}

# 酷我取直链（入参必须带 MUSIC_ 前缀）
kuwo_url(){
  local rid="$1" f="$CACHE_DIR/kuwo_play.json" url rnd
  case "$rid" in
    MUSIC_*) rid="${rid#MUSIC_}" ;;
    *) return 1 ;;
  esac
  rnd="C_APK_guanwang_$(date +%s)$$"
  curl -sSL --max-time 20 -A "$KUWO_UA" -e "$KUWO_REFERER" \
    "$KUWO_PLAY_API?f=web&source=kwplayercar_ar_6.0.0.9_B_jiakong_vh.apk&from=PC&type=convert_url_with_sign&br=$KUWO_BR&rid=$rid&user=$rnd" \
    -o "$f" 2>/dev/null || return 1
  url=$(jsonfilter -i "$f" -e '@.data.url' 2>/dev/null)
  case "$url" in
    http*) printf '%s' "$url"; return 0 ;;
    *) return 1 ;;
  esac
}

# 统一取链：按 id 前缀分发
song_url(){
  local id="$1"
  case "$id" in
    MUSIC_*) kuwo_url "$id" ;;
    *)       return 1 ;;   # 非酷我条目（历史网易云队列）已无可用直链
  esac
}

# 分类名 → 酷我榜单 id（精确优先，其次包含匹配）
kuwo_chart_pid(){
  local kw="$1" pair
  [ -n "$kw" ] || return 1
  for pair in $KUWO_CHARTS; do
    [ "${pair#*:}" = "$kw" ] && { printf '%s' "${pair%%:*}"; return 0; }
  done
  for pair in $KUWO_CHARTS; do
    case "${pair#*:}" in
      *"$kw"*) printf '%s' "${pair%%:*}"; return 0 ;;
    esac
  done
  return 1
}

# 酷我榜单歌曲 → 队列格式（MUSIC_<id>|歌名|歌手）
kuwo_chart_tracks(){
  local bid="$1" f="$CACHE_DIR/kuwo_bang.json" i=0 id name artist n=0
  curl -sSL --max-time 25 -A "$KUWO_UA" -e "$KUWO_REFERER" \
    "$KUWO_BANG_API?from=pc&fmt=json&pn=0&rn=$ONLINE_LIMIT&type=bang&data=content&id=$bid&show_copyright_off=1&pcmp4=1" \
    -o "$f" 2>/dev/null || return 1
  [ -s "$f" ] || return 1
  while [ "$i" -lt "$ONLINE_LIMIT" ]; do
    id=$(jsonfilter -i "$f" -e "@.musiclist[$i].id" 2>/dev/null)
    [ -z "$id" ] && break
    name=$(jsonfilter -i "$f" -e "@.musiclist[$i].name" 2>/dev/null)
    artist=$(jsonfilter -i "$f" -e "@.musiclist[$i].artist" 2>/dev/null)
    printf 'MUSIC_%s|%s|%s\n' "$id" "$name" "$artist"
    n=$((n+1))
    i=$((i+1))
  done
  [ "$n" -gt 0 ]
}

# ============================================================
# 在线列表解析（只走酷我）
#   chart  <榜单名>   如 "热歌榜" / "新歌榜" / "欧美榜"
#   category <分类名> 如 "流行" "摇滚" "古风" "粤语" "纯音乐"
#   new               新歌榜
# 说明：分类先映射到最接近的酷我榜单，失败再退关键词搜索。
# ============================================================

# 口语说法 → 标准分类名
normalize_category(){
  case "$1" in
    *纯音乐*|*轻音乐*|*器乐*|*轻音*)  echo "轻音乐" ;;
    *嘻哈*|*说唱*|*rap*|*RAP*)       echo "说唱" ;;
    *国风*|*古风*|*戏腔*)            echo "古风" ;;
    *二次元*|*动画*|*动漫*|*ACG*)     echo "动漫" ;;
    *影视*|*原声*|*OST*)             echo "影视原声" ;;
    *英文*|*欧美*|*外语*)            echo "欧美" ;;
    *日文*|*日语*)                   echo "日语" ;;
    *韩文*|*韩语*|*kpop*|*KPOP*)     echo "韩语" ;;
    *粤语*|*广东话*|*港乐*)           echo "粤语" ;;
    *抖音*|*神曲*|*网络*)            echo "网络歌曲" ;;
    *钢琴*)                          echo "钢琴" ;;
    *吉他*)                          echo "吉他" ;;
    *老歌*|*经典*)                   echo "经典" ;;
    *游戏*)                          echo "游戏" ;;
    *爵士*|*Jazz*|*jazz*)            echo "爵士" ;;
    *古典*)                          echo "古典" ;;
    *民谣*)                          echo "民谣" ;;
    *摇滚*|*金属*)                   echo "${1}" ;;
    *)                               echo "$1" ;;
  esac
}

# 是否在白名单内（不在表里的分类不猜，直接当歌名搜）
category_allowed(){
  local c="$1" x
  for x in $CATEGORY_LIST; do
    [ "$x" = "$c" ] && return 0
  done
  return 1
}

# 把在线列表写进 QUEUE_FILE（格式与搜索队列一致：id|name|artist）
resolve_online_list(){
  local mode="$1" kw="$2" result="" bid=""
  : > "$QUEUE_FILE"
  case "$mode" in
    new)
      # 新歌榜：只走酷我
      bid=$(kuwo_chart_pid "新歌榜")
      if [ -n "$bid" ]; then
        result=$(kuwo_chart_tracks "$bid")
        if [ -n "$result" ]; then
          printf '%s\n' "$result" > "$QUEUE_FILE"
          log "新歌榜走酷我 id=$bid"
          return 0
        fi
      fi
      log "新歌榜取列表失败"
      return 1
      ;;
    chart)
      kw=$(normalize_category "$kw")
      bid=$(kuwo_chart_pid "$kw")
      if [ -n "$bid" ]; then
        result=$(kuwo_chart_tracks "$bid")
        if [ -n "$result" ]; then
          printf '%s\n' "$result" > "$QUEUE_FILE"
          log "榜单「$kw」走酷我 id=$bid"
          return 0
        fi
      fi
      log "榜单未匹配「$kw」"
      return 1
      ;;
    category)
      kw=$(normalize_category "$kw")
      # 1) 酷我榜单：名字本身是榜单时最准
      bid=$(kuwo_chart_pid "$kw")
      if [ -n "$bid" ]; then
        result=$(kuwo_chart_tracks "$bid")
        if [ -n "$result" ]; then
          printf '%s\n' "$result" > "$QUEUE_FILE"
          log "分类「$kw」走酷我榜单 id=$bid"
          return 0
        fi
      fi
      category_allowed "$kw" || { log "未知分类「$kw」"; return 2; }
      # 2) 分类 → 酷我榜单近似。酷我的分类歌单接口要 token，不稳；榜单可播率最高，
      #    而且"流行/华语/欧美"这类词本来就没有对应榜单，用最接近的榜替代最实用。
      case "$kw" in
        流行|热门|热歌|神曲|网络歌曲) kc=热歌榜 ;;
        华语|国语|中文)                kc=中国歌曲排行榜 ;;
        欧美|英文)                     kc=欧美榜 ;;
        日语)                          kc=日本Oricon ;;
        韩语)                          kc=韩国Mnet ;;
        日韩)                          kc=日韩榜 ;;
        经典|怀旧|老歌)                kc=经典榜 ;;
        新歌|最新)                     kc=新歌榜 ;;
        英国*)                         kc=英国UK榜 ;;
        美国*|Billboard*)              kc=美国Billboard ;;
        *)                             kc="" ;;
      esac
      if [ -n "$kc" ]; then
        bid=$(kuwo_chart_pid "$kc")
        if [ -n "$bid" ]; then
          result=$(kuwo_chart_tracks "$bid")
          if [ -n "$result" ]; then
            printf '%s\n' "$result" > "$QUEUE_FILE"
            log "分类「$kw」→ 酷我榜单「$kc」id=$bid"
            return 0
          fi
        fi
      fi
      # 3) 酷我关键词搜索：最后兜底
      #    注意不能把它提到前面——"流行"会被当成歌名，搜出一首叫《流行》的歌，
      #    整张列表全是同名的零散单曲（这就是"播放流行音乐结果放了一首流行"的由来）。
      result=$(kuwo_search "$kw")
      if [ -n "$result" ]; then
        printf '%s\n' "$result" > "$QUEUE_FILE"
        log "分类「$kw」走酷我搜索（兜底）"
        return 0
      fi
      log "分类「$kw」两种方式全失败"
      return 1
      ;;
    *)        return 1 ;;
  esac
  # 走到这里说明各分支都没取到列表
  return 1
}


# ---------- 音源 2：小爱内置 ----------
native_play(){
  local kw="$1"
  # 把关键词整理成自然语言指令
  case "$kw" in
    播放*|来一首*|放*) ;;
    *) kw="播放$kw" ;;
  esac
  ubus call mibrain ai_service "{\"tts\":1,\"nlp\":1,\"nlp_text\":\"$kw\"}" 2>/dev/null
}

# ---------- 播放控制 ----------
play_url(){
  local url="$1" type="$PLAYER_TYPE"
  ubus call mediaplayer player_play_url \
    "{\"url\":\"$url\",\"type\":$type,\"media\":\"app_ios\"}" 2>/dev/null
}

operation(){
  local a="$1"
  ubus call mediaplayer player_play_operation "{\"action\":\"$a\"}" 2>/dev/null
}

# ---------- 核心：按优先级解析一个关键词 -> 写入队列 ----------
resolve_to_queue(){
  local kw="$1" result="" src
  : > "$QUEUE_FILE"
  for src in $SOURCE_ORDER; do
    # 若网页锁定了单一来源，跳过其它
    if [ "$MUSIC_SOURCE" != "auto" ] && [ "$src" != "$MUSIC_SOURCE" ]; then
      continue
    fi
    case "$src" in
      kuwo)
        log "尝试音源[0] 酷我（免登录正版）..."
        result=$(kuwo_search "$kw")
        if [ -n "$result" ]; then
          printf '%s\n' "$result" > "$QUEUE_FILE"
          echo "kuwo"; return 0
        fi
        log "  酷我无结果，降级下一源"
        ;;
      native)
        log "使用音源[1] 小爱内置播放: $kw"
        native_play "$kw"
        echo "native"; return 0
        ;;
    esac
  done
  return 1
}

# ---------- 从队列播放第 N 首（自动跳过坏链，坏链尝试其它源）----------
play_queue_index(){
  local idx="$1" kw="$2" total line id name artist real fails=0
  total=$(grep -c '|' "$QUEUE_FILE" 2>/dev/null)
  [ "$total" -eq 0 ] && return 1
  while [ "$idx" -le "$total" ]; do
    line=$(sed -n "${idx}p" "$QUEUE_FILE")
    id=$(printf '%s' "$line" | awk -F'|' '{print $1}')
    name=$(printf '%s' "$line" | awk -F'|' '{print $2}')
    artist=$(printf '%s' "$line" | awk -F'|' '{print $3}')
    log "播放 [$idx/$total] $name - $artist"
    real=$(song_url "$id")
    if [ -n "$real" ] && play_url "$real"; then
      echo "$idx" > /tmp/music_current_index
      set_now "$name" "$artist"
      sleep 2          # player_play_url 是异步的，等播放器真的起来
      report_mdplay "$id"
      return 0
    fi
    fails=$((fails + 1))
    log "  该曲直链不可用，跳过（连续失败 $fails）"
    # 连跳 3 首就停手：避免整张列表几秒内被跳完，听感就是"疯狂切歌"
    if [ "$fails" -ge 3 ]; then
      log "连续 3 首不可播，停止本次连播"
      return 2
    fi
    idx=$((idx+1))
  done
  # 队列到头了：由调用方决定是否交还原生，这里绝不自己开口说话
  return 1
}

# ---------- 单实例锁：多次点击不叠出多个连播进程互相抢播放 ----------
acquire_play_lock(){
  local lf=/tmp/music_play.lock pid
  if [ -f "$lf" ]; then
    pid=$(cat "$lf" 2>/dev/null)
    case "$pid" in
      ''|*[!0-9]*) ;;
      *) [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null ;;
    esac
  fi
  echo $$ > "$lf"
}
release_play_lock(){
  [ "$(cat /tmp/music_play.lock 2>/dev/null)" = "$$" ] && rm -f /tmp/music_play.lock
}
# 当前播放信息（给网页"音乐中心"读，避免显示"尚未播放"）
set_now(){
  printf '%s|%s\n' "$1" "$2" > /tmp/music_now 2>/dev/null
}
clear_now(){
  : > /tmp/music_now 2>/dev/null
}

# ---------- 用户暂停标记 ----------
# 关键：ubus 的 status 只有 1=播放、2=暂停/停止，暂停和"播完了"都是 2，无法区分。
# 所以用标记文件记录"这是用户主动暂停"，连播循环看到标记就原地等，绝不切下一首。
PAUSE_FLAG=/tmp/music_user_pause
STOP_FLAG=/tmp/music_stop.flag
mark_pause(){ printf '%s\n' "$(date '+%H:%M:%S')" > "$PAUSE_FLAG" 2>/dev/null; }
clear_pause(){ rm -f "$PAUSE_FLAG" 2>/dev/null; }
user_paused(){ [ -f "$PAUSE_FLAG" ]; }

# 播放进度：输出 "位置 时长"（毫秒），取不到就输出 "0 0"
player_detail(){
  local s p d
  s=$(ubus -t 2 call mediaplayer player_get_play_status 2>/dev/null | tr -d '\\ \n\t')
  p=$(printf '%s' "$s" | sed -n 's/.*"position":\([0-9]*\).*/\1/p' | head -1)
  d=$(printf '%s' "$s" | sed -n 's/.*"duration":\([0-9]*\).*/\1/p' | head -1)
  printf '%s %s\n' "${p:-0}" "${d:-0}"
}

# 等一首歌真正结束：返回 0=自然播完 / 1=超时 / 2=被停止
# 规则：
#   - 有用户暂停标记 → 原地等（最多 60 分钟），不切歌
#   - status=1 → 继续等
#   - status=2 且进度明显没到结尾 → 视为"外部暂停"（语音喊暂停），也原地等
#   - status=2 且已到结尾/无进度信息 → 认为播完
wait_track_end(){
  local idle=0 hold=0 p d
  while :; do
    [ -f "$STOP_FLAG" ] && return 2
    if user_paused; then
      # 原生媒体服务偶尔会把播放顶回来（云端会话未清），暂停期间强制压住，
      # 否则会出现"暂停十分钟后自己又响了"。
      is_playing && operation pause
      hold=$((hold+1)); [ "$hold" -ge 1800 ] && return 1
      sleep 2; continue
    fi
    if is_playing; then idle=0; hold=0; sleep 2; continue; fi
    idle=$((idle+1))
    if [ "$idle" -ge 3 ]; then
      set -- $(player_detail)
      p=${1:-0}; d=${2:-0}
      if [ "$d" -gt 10000 ] && [ "$p" -gt 0 ] && [ $((d-p)) -gt 5000 ]; then
        # 停在中间 = 被暂停（不是播完），继续等
        hold=$((hold+1)); [ "$hold" -ge 150 ] && return 1
        sleep 2; continue
      fi
      return 0
    fi
    sleep 2
  done
}

# ---------- 状态轮询：播放是否结束 ----------
# 播放状态：ubus 返回的是多层转义串，形如  { "info": "{ \"status\": 1, ...
# 必须去掉反斜杠和空格再比对，否则永远匹配不到（这是之前"几秒就切歌"的真因）
player_status(){
  local s
  s=$(ubus -t 2 call mediaplayer player_get_play_status 2>/dev/null)
  [ -n "$s" ] || { echo -1; return; }
  printf '%s' "$s" | tr -d '\\ \n\t' | sed -n 's/.*"status":\([-0-9]*\).*/\1/p' | head -1
}
is_playing(){
  [ "$(player_status)" = "1" ]
}

# 把"本地音源正在播什么"上报给原生媒体服务。
# 手机 APP 的"正在播放"读的是原生云端状态，第三方直链原生并不知情，
# 所以不报的话 APP 会一直停在上一首原生歌曲（标题/封面都是错的）。
# 云端的标题/封面/歌词按小米自己的 audio_id 取，我们给不了；但时长、进度、来源能对齐，
# 至少不会出现"APP 显示 A、音箱在放 B"的偏差。
report_mdplay(){
  local raw dur pos vol
  raw=$(ubus -t 2 call mediaplayer player_get_play_status 2>/dev/null | tr -d '\n')
  dur=$(printf '%s' "$raw" | sed -n 's/.*"duration": *\([0-9][0-9]*\).*/\1/p')
  pos=$(printf '%s' "$raw" | sed -n 's/.*"position": *\([0-9][0-9]*\).*/\1/p')
  vol=$(printf '%s' "$raw" | sed -n 's/.*"volume": *\([0-9][0-9]*\).*/\1/p')
  case "$dur" in ''|*[!0-9]*) return 0 ;; esac
  case "$pos" in ''|*[!0-9]*) pos=0 ;; esac
  case "$vol" in ''|*[!0-9]*) vol=15 ;; esac
  ubus -t 2 call mediaplayer set_mdplay_info \
    "{\"volume\":$vol,\"play_status\":1,\"loop_type\":0,\"media_type\":3,\"audio_id\":\"$1\",\"audio_pos\":$pos,\"audio_length\":$dur,\"cp_name\":\"kuwo\",\"cp_id\":\"kuwo\"}" \
    >/dev/null 2>&1
}

# ---------- 单一连播器（DJ）----------
# 必须保证同一时刻只有一个循环在推进队列。否则网页点播、语音点歌、续播
# 会各起一个循环，各自读同一份队列文件各自往后播，表现就是
# "跳歌/串歌/暂停半天后自己又响了"。
DJ_PID=/tmp/music_dj.pid
DJ_START=/tmp/music_dj.start
DJ_WAIT=/tmp/music_dj.wait

dj_kill(){
  local p
  p=$(cat "$DJ_PID" 2>/dev/null)
  case "$p" in
    ''|*[!0-9]*) ;;
    *) [ "$p" != "$$" ] && kill -9 "$p" 2>/dev/null ;;
  esac
  rm -f "$DJ_PID" "$DJ_START" "$DJ_WAIT"
}

# 把"下一首从这里开始"告诉连播器；已经在跑就不重启
dj_request(){
  local idx="${1:-1}" wait_first="${2:-0}" p
  printf '%s\n' "$idx" > "$DJ_START"
  [ "$wait_first" != "1" ] || : > "$DJ_WAIT"
  p=$(cat "$DJ_PID" 2>/dev/null)
  case "$p" in
    ''|*[!0-9]*) ;;
    *) [ "$p" != "$$" ] && kill -0 "$p" 2>/dev/null && return 0 ;;
  esac
  ( dj_loop_body ) >/dev/null 2>&1 &
}

dj_loop_body(){
  local idx total rc w
  echo $$ > "$DJ_PID"
  echo $$ > /tmp/music_play.lock
  if [ -f "$DJ_WAIT" ]; then
    rm -f "$DJ_WAIT"
    wait_track_end
    [ "$?" -eq 0 ] || { rm -f "$DJ_PID"; return 0; }
  fi
  idx=$(cat "$DJ_START" 2>/dev/null)
  case "$idx" in ''|*[!0-9]*) idx=1 ;; esac
  while :; do
    rm -f "$DJ_START"
    total=$(grep -c '|' "$QUEUE_FILE" 2>/dev/null)
    [ "$total" -gt 0 ] || break
    [ "$idx" -ge 1 ] || idx=1
    [ "$idx" -le "$total" ] || break
    play_queue_index "$idx" "${KW:-}"
    rc=$?
    [ "$rc" -eq 2 ] && break
    w=0
    while [ "$w" -lt 5 ]; do
      is_playing && break
      user_paused && break
      sleep 2; w=$((w+1))
    done
    [ -f "$DJ_START" ] && { idx=$(cat "$DJ_START"); continue; }
    wait_track_end
    # 只有"正常播完"(0) 才推进下一首；返回 1(暂停超时) / 2(被停止) 都要停住，
    # 否则用户暂停半小时后，连播器会自己把下一首放起来。
    [ "$?" -eq 0 ] || break
    [ -f "$DJ_START" ] && { idx=$(cat "$DJ_START"); continue; }
    idx=$((idx+1))
  done
  rm -f "$DJ_PID"
  [ "$(cat /tmp/music_play.lock 2>/dev/null)" = "$$" ] && rm -f /tmp/music_play.lock
}

# ============================================================
# 主流程
# ============================================================
CMD="$1"; shift
KW="$*"

case "$CMD" in
  search)
    # 队列文件是唯一真相：重写它之前必须停掉正在跑的连播，
    # 否则旧循环会按新队列的序号继续播，表现就是"列表是 A，声音是 B"。
    dj_kill
    src=$(resolve_to_queue "$KW") || { log "搜索失败"; exit 1; }
    log "音源=$src  结果已写入 $QUEUE_FILE"
    cat "$QUEUE_FILE"
    ;;
  play)
    clear_pause
    src=$(resolve_to_queue "$KW") || exit 1
    if [ "$src" = "kuwo" ]; then
      play_queue_index 1 "$KW"
    fi
    ;;
  id)
    id="$1"
    clear_pause
    dj_kill                    # 只留一个连播者
    acquire_play_lock          # 点单曲时掐掉正在跑的连播，避免两个进程抢播放器
    # 从队列反查歌名：直链失效时只能按歌名交还原生，绝不能把数字 ID 当关键词
    line=$(awk -F'|' -v i="$id" '$1==i{print; exit}' "$QUEUE_FILE" 2>/dev/null)
    name=$(printf '%s' "$line" | awk -F'|' '{print $2}')
    artist=$(printf '%s' "$line" | awk -F'|' '{print $3}')
    if [ -n "$name" ] && [ -n "$artist" ]; then nm="$name - $artist"; else nm="$name"; fi
    real=$(song_url "$id")
    if [ -n "$real" ] && play_url "$real"; then
      log "按ID播放成功: $id ($nm)"
      set_now "$name" "$artist"
      # 关键：把当前曲目在队列里的序号写进去，否则网页播放列表一直高亮第一首
      qidx=$(awk -F'|' -v i="$id" '$1==i{print NR; exit}' "$QUEUE_FILE" 2>/dev/null)
      [ -n "$qidx" ] && echo "$qidx" > /tmp/music_current_index
      # 点单曲不是"只听这一首"：这首放完由唯一连播器接着往下走
      [ -n "$qidx" ] && dj_request $((qidx+1)) 1
      echo "played=url"; [ -n "$nm" ] && echo "name=$nm"
      exit 0
    fi
    if [ -n "$name" ]; then
      log "直链无效（无版权/需会员），按歌名交还原生: $nm"
      native_play "$name $artist"
      echo "played=native"; echo "name=$nm"
    else
      log "直链无效，且队列里找不到 ID=$id 的歌名"
      echo "played=error"; echo "name=ID $id"
      exit 1
    fi
    ;;
  playlist)
    clear_pause
    LOOP="${2:-0}"            # 第二个参数：1=循环
    KW="$1"
    dj_kill
    acquire_play_lock
    echo $$ > "$DJ_PID"
    src=$(resolve_to_queue "$KW") || exit 1
    [ "$src" = "native" ] && exit 0
    total=$(grep -c '|' "$QUEUE_FILE" 2>/dev/null)
    [ "$total" -eq 0 ] && exit 1
    idx=1
    played=0
    while [ "$idx" -le "$total" ]; do
      play_queue_index "$idx" "$KW"
      rc=$?
      [ "$rc" -eq 2 ] && { log "连播中止（连续无版权）"; break; }
      [ "$rc" -eq 0 ] && played=$((played+1))
      # 先等播放器真的开始（最多 10 秒），否则会被当成"已播完"直接跳过
      w=0
      while [ "$w" -lt 5 ]; do
        is_playing && break
        user_paused && break
        sleep 2; w=$((w+1))
      done
      # 等待当前曲目播完（暂停不算播完）
      wait_track_end
      # 只有正常播完(0) 才推进；暂停超时(1)/被停止(2) 都必须停住
      [ "$?" -eq 0 ] || { log "连播结束（暂停超时或被停止）"; break; }
      idx=$((idx+1))
      if [ "$idx" -gt "$total" ] && [ "$LOOP" = "1" ]; then
        idx=1   # 循环播放
      fi
    done
    # 一首都没播出来才交还原生（避免小爱反复开口"好啊，播放..."）
    [ "$played" -eq 0 ] && { log "整张列表均不可播，交还原生"; native_play "$KW"; }
    rm -f "$DJ_PID"
    release_play_lock
    ;;
  chart|category|new)
    clear_pause
    dj_kill
    acquire_play_lock          # 同一时刻只允许一个连播进程
    echo $$ > "$DJ_PID"
    # 榜单 / 分类歌单 / 新歌榜：解析成队列后整列表连续播放
    resolve_online_list "$CMD" "$KW" || {
      log "在线列表解析失败，交还原生"
      native_play "${KW:-热门歌曲}"
      release_play_lock
      exit 1
    }
    total=$(grep -c '|' "$QUEUE_FILE" 2>/dev/null)
    [ "$total" -eq 0 ] && { log "队列为空"; release_play_lock; exit 1; }
    log "开始连播 $total 首"
    idx=1
    played=0
    while [ "$idx" -le "$total" ]; do
      play_queue_index "$idx" "$KW"
      rc=$?
      [ "$rc" -eq 2 ] && { log "连播中止（连续无版权）"; break; }
      [ "$rc" -eq 0 ] && played=$((played+1))
      w=0
      while [ "$w" -lt 5 ]; do
        is_playing && break
        user_paused && break
        sleep 2; w=$((w+1))
      done
      # 等待当前曲目播完（暂停不算播完）
      wait_track_end
      # 只有正常播完(0) 才推进；暂停超时(1)/被停止(2) 都必须停住
      [ "$?" -eq 0 ] || { log "连播结束（暂停超时或被停止）"; break; }
      idx=$((idx+1))
    done
    [ "$played" -eq 0 ] && { log "整张列表均不可播，交还原生"; native_play "${KW:-热门歌曲}"; }
    log "连播结束（成功 $played/$total 首）"
    release_play_lock
    ;;
  resume)
    # 有暂停标记 = 从暂停处继续；没有标记就按"下一首"理解
    if user_paused; then
      clear_pause
      # 注意：mediaplayer 没有 resume 动作（调用成功但不会继续），恢复要用 play
      operation play
      echo "已继续播放"
    else
      acquire_play_lock
      cur=1
      [ -f /tmp/music_current_index ] && cur=$(cat /tmp/music_current_index)
      cur=$((cur+1))
      play_queue_index "$cur" "${KW:-儿歌}"
      release_play_lock
    fi
    ;;
  next)
    clear_pause
    acquire_play_lock
    cur=1
    [ -f /tmp/music_current_index ] && cur=$(cat /tmp/music_current_index)
    cur=$((cur+1))
    play_queue_index "$cur" "${KW:-儿歌}"
    release_play_lock
    ;;
  prev)
    clear_pause
    acquire_play_lock
    cur=1
    [ -f /tmp/music_current_index ] && cur=$(cat /tmp/music_current_index)
    cur=$((cur-1)); [ "$cur" -lt 1 ] && cur=1
    play_queue_index "$cur" "${KW:-儿歌}"
    release_play_lock
    ;;
  pause)
    # 只暂停，不抢锁（抢锁会杀掉连播进程）；打标记让连播循环原地等待
    operation pause
    mark_pause
    echo "已暂停"
    ;;
  stop)
    # 停 = 停播放 + 杀掉连播循环 + 释放锁，否则会自己又"复活"
    touch "$STOP_FLAG"
    clear_pause
    acquire_play_lock
    operation stop
    clear_now
    : > "$QUEUE_FILE" 2>/dev/null
    rm -f /tmp/music_current_index 2>/dev/null
    release_play_lock
    rm -f "$STOP_FLAG" 2>/dev/null
    echo "已停止"
    ;;
  now)
    # 给网页读的当前播放信息：state|name|artist|status
    # 注意 status=2 既可能是暂停也可能是播完，只有打了暂停标记才认定"暂停"
    st=$(player_status)
    nm=""; ar=""
    [ -f /tmp/music_now ] && { nm=$(cut -d'|' -f1 /tmp/music_now 2>/dev/null); ar=$(cut -d'|' -f2 /tmp/music_now 2>/dev/null); }
    if [ "$st" = "1" ]; then state=playing
    elif user_paused; then state=paused
    else state=idle; fi
    printf '%s|%s|%s|%s\n' "$state" "$nm" "$ar" "$st"
    ;;
  status)
    ubus -t 1 call mediaplayer player_get_play_status 2>/dev/null
    echo
    echo "当前队列: $(grep -c '|' "$QUEUE_FILE" 2>/dev/null) 首"
    echo "当前音源配置: $MUSIC_SOURCE  顺序: $SOURCE_ORDER"
    ;;
  fallback)
    native_play "$KW"
    ;;
  probe)
    log "=== 两音源自检 ==="
    echo "[1] 酷我:"
    r=$(kuwo_search 儿歌 2>/dev/null | head -1)
    [ -n "$r" ] && echo "  ✓ 搜索正常: $r" || echo "  ✗ 搜索失败"
    echo "[2] 小爱内置:"
    if ubus list 2>/dev/null | grep -q mibrain; then echo "  ✓ mibrain 可用"; else echo "  ✗ mibrain 不可用"; fi
    ;;
  *)
    echo "用法: sh music.sh {search|play|playlist|chart|category|new|resume|next|prev|pause|stop|status|now|fallback|probe|id} [参数]"
    echo "  chart <榜单名|id>   例: sh music.sh chart 热歌榜"
    echo "  category <分类名>   例: sh music.sh category 流行"
    echo "  new                 新歌榜连播"
    exit 1
    ;;
esac
