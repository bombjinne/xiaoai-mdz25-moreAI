#!/bin/sh
# ============================================================
# api_music.sh —— 音乐控制 API（转发 /data/music.sh）
#   POST action=search|id|play|playlist|pause|stop|prev|next|resume|fallback|probe|status|tts_test|queue|volume
#   GET  action=queue 返回当前播放队列+index；action=volume 读音量；set=1&vol=N 设音量
# ============================================================
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SELF_DIR/common.sh"

json_header
parse_params

ACTION=$(get_param action)
Q=$(get_param q)
ID=$(get_param id)
LOOP=$(get_param loop)
TXT=$(get_param text)
VOL=$(get_param vol)
SETV=$(get_param set)
MUSIC=/data/music.sh

run_music(){ MUSIC_CONFIG=/data/music.env sh "$MUSIC" "$@" 2>/dev/null; }

# 内部值(0-255) -> App 刻度(0-100)，按实测映射反查
vol_pct(){
  awk -v g="$1" 'BEGIN{
    split("0 40 80 100 110 120 140 175 225 255",gv," ");
    split("0 5 10 15 20 25 30 50 80 100",pv," ");
    if(g<=gv[2]){printf "%d\n",pv[2]*g/gv[2];exit}
    for(i=3;i<=10;i++){if(g<=gv[i]){printf "%d\n",pv[i-1]+(pv[i]-pv[i-1])*(g-gv[i-1])/(gv[i]-gv[i-1]);exit}}
    print 100
  }'
}

[ -f "$MUSIC" ] || {
  # 音乐脚本未部署即返回真实失败，不返回模拟数据
  json_fail "music.sh 尚未部署到 /data"
  cgi_cleanup; exit 0
}

case "$ACTION" in
  search)
    [ -n "$Q" ] || { json_fail "请填写关键词"; cgi_cleanup; exit 0; }
    ERRLOG=/tmp/music_search.err
    OUT=$(MUSIC_CONFIG=/data/music.env sh "$MUSIC" search "$Q" 2>"$ERRLOG")
    SRC=$(grep -o '音源=[a-z]*' "$ERRLOG" 2>/dev/null | head -1 | cut -d= -f2)
    [ -n "$SRC" ] || SRC=$(sed -n 's/^MUSIC_SOURCE=//p' /data/music.env 2>/dev/null | head -1)
    [ -n "$SRC" ] || SRC="auto"
    SONGS=$(printf '%s\n' "$OUT" | awk -F'|' '
      NF>=2 {
        n2=$2; n3=$3
        gsub(/\\/,"\\\\",n2); gsub(/"/,"\\\"",n2)
        gsub(/\\/,"\\\\",n3); gsub(/"/,"\\\"",n3)
        printf "%s{\"id\":\"%s\",\"name\":\"%s\",\"artist\":\"%s\"}", (n++?",":""), $1, n2, n3
      }')
    echo "{\"ok\":true,\"source\":\"$SRC\",\"songs\":[$SONGS]}"
    ;;

  id)
    [ -n "$ID" ] || { json_fail "缺少歌曲 ID"; cgi_cleanup; exit 0; }
    ERRF=/tmp/music_id.err
    OUT=$(MUSIC_CONFIG=/data/music.env sh "$MUSIC" id "$ID" 2>"$ERRF")
    MODE=$(printf '%s\n' "$OUT" | sed -n 's/^played=//p' | head -1)
    NAME=$(printf '%s\n' "$OUT" | sed -n 's/^name=//p'    | head -1)
    NAME=$(json_escape "$NAME")
    case "$MODE" in
      url)    echo "{\"ok\":true,\"mode\":\"url\",\"msg\":\"已按原曲直链播放：$NAME\"}" ;;
      native) echo "{\"ok\":true,\"mode\":\"native\",\"msg\":\"该曲直链不可用（无版权/需会员），已按歌名交小爱原生播放：$NAME\"}" ;;
      *)
        ERR=$(tail -n 2 "$ERRF" 2>/dev/null | tr '\n' ' ')
        json_fail "播放失败：$(json_escape "$ERR")"
        ;;
    esac
    ;;

  play|fallback)
    [ -n "$Q" ] || Q="儿歌"
    run_music "$ACTION" "$Q" >/dev/null 2>&1
    json_ok "已开始播放"
    ;;

  playlist)
    [ -n "$Q" ] || Q="儿歌"
    [ -n "$LOOP" ] || LOOP=0
    # 长任务后台运行，避免 CGI 超时
    ( MUSIC_CONFIG=/data/music.env sh "$MUSIC" playlist "$Q" "$LOOP" >/tmp/music_playlist.log 2>&1 & )
    json_ok "连播任务已启动"
    ;;

  cats)
    echo '{"ok":true,"groups":[{"name":"榜单","items":["热歌榜","新歌榜","欧美榜","日韩榜","经典榜","中国歌曲排行榜","美国Billboard","英国UK榜","韩国Mnet","日本Oricon"]},{"name":"风格","items":["流行","摇滚","民谣","电子","说唱","轻音乐","爵士","古典","古风","粤语","华语","日语","韩语"]},{"name":"场景","items":["清晨","夜晚","学习","工作","午休","驾车","运动","旅行","怀旧","治愈","放松"]}]}'
    ;;

  category)
    [ -n "$Q" ] || { json_fail "请选择分类"; cgi_cleanup; exit 0; }
    # 连播是长任务，后台跑避免 CGI 超时
    ( MUSIC_CONFIG=/data/music.env sh "$MUSIC" category "$Q" >/tmp/music_category.log 2>&1 & )
    json_ok "分类「$Q」已开始播放"
    ;;

  now)
    # 当前播放信息：state|name|artist|status（由 music.sh now 给出，含设备真实播放状态）
    OUT=$(run_music now 2>/dev/null | tail -1)
    STATE=$(printf '%s' "$OUT" | cut -d'|' -f1)
    NAMEN=$(printf '%s' "$OUT" | cut -d'|' -f2)
    ARTN=$(printf '%s' "$OUT" | cut -d'|' -f3)
    [ -n "$STATE" ] || STATE=idle
    echo "{\"ok\":true,\"state\":\"$STATE\",\"name\":\"$(json_escape "$NAMEN")\",\"artist\":\"$(json_escape "$ARTN")\"}"
    ;;

  pause|stop|prev|next|resume|probe|status)
    OUT=$(run_music "$ACTION" 2>/dev/null)
    echo "{\"ok\":true,\"msg\":\"$(json_escape "${OUT:-已执行}")\"}"
    ;;

  jump)
    # 按播放列表序号跳转：从 QUEUE_FILE 取第 i 首的 id，交给 music.sh id 播放
    JI=$(get_param i)
    case "$JI" in ''|*[!0-9]*) json_fail "缺少有效的曲目序号"; cgi_cleanup; exit 0;; esac
    JID=$(sed -n "${JI}p" /tmp/music_queue 2>/dev/null | awk -F'|' '{print $1}')
    [ -n "$JID" ] || { json_fail "第 $JI 首不存在"; cgi_cleanup; exit 0; }
    ERRJ=/tmp/music_jump.err
    OUT=$(MUSIC_CONFIG=/data/music.env sh "$MUSIC" id "$JID" 2>"$ERRJ")
    JNAME=$(sed -n "${JI}p" /tmp/music_queue 2>/dev/null | awk -F'|' '{print $2}')
    printf '{"ok":true,"msg":"已跳转到第 %s 首：%s","i":%s,"id":"%s"}\n' \
      "$JI" "$(json_escape "$JNAME")" "$JI" "$(json_escape "$JID")"
    ;;

  queue)
    # 当前播放队列：读 /tmp/music_queue（id|name|artist 每行一首）+ /tmp/music_current_index
    QUEUE=/tmp/music_queue
    CUR=$(cat /tmp/music_current_index 2>/dev/null)
    case "$CUR" in ''|*[!0-9]*) CUR=0;; esac
    LIST=""; n=0
    if [ -f "$QUEUE" ]; then
      while IFS='|' read -r qid qname qartist; do
        [ -z "$qid" ] && continue
        n=$((n+1))
        qname=$(printf '%s' "$qname" | sed 's/\\/\\\\/g; s/"/\\"/g')
        qartist=$(printf '%s' "$qartist" | sed 's/\\/\\\\/g; s/"/\\"/g')
        [ -n "$LIST" ] && LIST="$LIST,"
        LIST="$LIST{\"i\":$n,\"id\":\"$qid\",\"name\":\"$qname\",\"artist\":\"$qartist\"}"
      done < "$QUEUE"
    fi
    printf '{"ok":true,"current":%s,"total":%s,"list":[%s]}\n' "$CUR" "$n" "$LIST"
    ;;

  volume)
    # 音量：统一走 ubus player_set_volume（与手机 App 完全同一套），刻度 0-100
    # 关键：绝不再碰 amixer Master（硬件增益基线），否则网页与 App 变成两套音量相乘
    # mysoftvol 内部值(0-255) -> App 刻度(0-100) 用实测映射反查
    GETV=$(ubus -t 2 call mediaplayer get_media_volume 2>/dev/null | sed -n 's/.*"volume"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -1)
    case "$GETV" in ''|*[!0-9]*) GETV=0;; esac
    PCT=$(vol_pct "$GETV")
    if [ "$SETV" = "1" ]; then
      case "$VOL" in
        ''|*[!0-9]*) json_fail "音量必须是 0-100 的整数"; cgi_cleanup; exit 0 ;;
      esac
      [ "$VOL" -gt 100 ] && VOL=100
      [ "$VOL" -lt 0 ] && VOL=0
      # 吸附到固件实际支持的档位，避免"设12却落回10"的跳变
      VOL=$(awk -v v="$VOL" 'BEGIN{
        split("0 5 10 15 20 25 30 40 50 60 70 80 90 100",s," ");
        best=s[1]; bd=999;
        for(i=1;i<=13;i++){ d=v-s[i]; if(d<0)d=-d; if(d<bd){bd=d;best=s[i]} }
        print best
      }')
      ubus -t 3 call mediaplayer player_set_volume "{\"volume\":$VOL}" >/dev/null 2>&1
      # 等固件稳定后回读真实值，避免前端先显示请求值再跳变
      sleep 0.35
      GETV=$(ubus -t 2 call mediaplayer get_media_volume 2>/dev/null | sed -n 's/.*"volume"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -1)
      case "$GETV" in ''|*[!0-9]*) GETV=0;; esac
      PCT=$(vol_pct "$GETV")
    fi
    printf '{"ok":true,"percent":%s,"appvol":%s,"raw":%s,"min":0,"max":100,"msg":"音量 %s%%（与手机 App 同步）"}\n' \
      "$PCT" "$PCT" "$GETV" "$PCT"
    ;;

  progress)
    # 播放进度：读 ubus player_get_play_status 的 play_song_detail.position/duration（毫秒）
    # 返回多层转义串，先去掉反斜杠/空格再 sed 取值
    S=$(ubus -t 2 call mediaplayer player_get_play_status 2>/dev/null | tr -d '\\ \n\t')
    P=$(printf '%s' "$S" | sed -n 's/.*"position":\([0-9]*\).*/\1/p' | head -1)
    D=$(printf '%s' "$S" | sed -n 's/.*"duration":\([0-9]*\).*/\1/p' | head -1)
    case "$P" in ''|*[!0-9]*) P=0;; esac
    case "$D" in ''|*[!0-9]*) D=0;; esac
    printf '{"ok":true,"position":%s,"duration":%s}\n' "$P" "$D"
    ;;

  seek)
    # 拖动进度条跳转：mediaplayer player_set_positon（固件里就是这个拼写），position 单位毫秒
    POS=$(get_param pos)
    case "$POS" in ''|*[!0-9]*) json_fail "缺少有效的播放位置"; cgi_cleanup; exit 0;; esac
    ubus -t 3 call mediaplayer player_set_positon "{\"position\":$POS,\"media\":\"app_ios\"}" >/dev/null 2>&1
    printf '{"ok":true,"msg":"已跳转到 %s 秒","pos":%s}\n' "$((POS/1000))" "$POS"
    ;;

  tts_test)
    # 试听必须走“当前选中的引擎 + 音色”，不能再固定交给小爱原生
    ENGINE=$(sed -n 's/^TTS_ENGINE=//p' /data/native_first.env 2>/dev/null | head -1)
    VOICE=$(sed -n 's/^DEVICE_TTS_VOICE=//p' /data/native_first.env 2>/dev/null | head -1)
    BIN=$(sed -n 's/^DEVICE_TTS_BIN=//p' /data/native_first.env 2>/dev/null | head -1)
    SRV=$(sed -n 's/^TTS_SERVER=//p' /data/native_first.env 2>/dev/null | head -1)
    VIN=$(get_param voice);  [ -n "$VIN" ] && VOICE="$VIN"
    TIN=$(get_param text);   [ -n "$TIN" ] && TXT="$TIN"
    [ -n "$ENGINE" ] || ENGINE=native
    [ -n "$VOICE" ]  || VOICE=zh-CN-YunjianNeural
    [ -n "$BIN" ]    || BIN=/data/ettsc
    [ -n "$TXT" ]    || TXT="你好，我是小爱。这是当前选中的音色效果，请听听合不合适。"
    OUT=/data/www/tts_preview.mp3          # /www 绑定在 /data/www，httpd 可直接取
    PVLOG=/tmp/tts_preview.log

    play_local_http(){
      # 本机 http 播放，绕开 mediaplayer 对本地文件的限制
      ubus call mediaplayer player_play_url \
        "{\"url\":\"http://127.0.0.1:8080/tts_preview.mp3?t=$(date +%s)\",\"type\":${PLAYER_TYPE:-1},\"media\":\"app_ios\"}" >/dev/null 2>&1
    }

    case "$ENGINE" in
      device)
        [ -x "$BIN" ] || { json_fail "未找到设备端 TTS 可执行文件：$BIN"; cgi_cleanup; exit 0; }
        rm -f "$OUT" 2>/dev/null
        "$BIN" "$TXT" "$OUT" "$VOICE" >"$PVLOG" 2>&1
        if [ -s "$OUT" ]; then
          BYTES=$(wc -c < "$OUT" 2>/dev/null)
          play_local_http
          echo "{\"ok\":true,\"engine\":\"device\",\"voice\":\"$(json_escape "$VOICE")\",\"bytes\":${BYTES:-0},\"msg\":\"设备端 ettsc 已用 $VOICE 合成并播放（${BYTES:-0} 字节）\"}"
        else
          ERR=$(tail -n 3 "$PVLOG" 2>/dev/null | tr '\n' ' ')
          json_fail "设备端合成失败：$(json_escape "$ERR")"
        fi
        ;;
      server)
        # 小爱原生档在配置里用哨兵 TTS_SERVER=http://127.0.0.1:9 表示，
        # 不能真的去 curl 这个端口（必然失败）。识别哨兵 → 走原生 ubus。
        case "$SRV" in
          *127.0.0.1:9*)
            T2=$(json_escape "$TXT")
            ubus -t 8 call mibrain text_to_speech "{\"text\":\"$T2\",\"caller\":\"web_preview\",\"codec\":\"mp3\",\"volume\":100,\"save\":0,\"play\":1}" >/dev/null 2>&1
            echo "{\"ok\":true,\"engine\":\"native\",\"voice\":\"小爱原生\",\"msg\":\"已交小爱原生朗读（音色由小米云端决定）\"}"
            ;;
          http*)
            rm -f "$OUT" 2>/dev/null
            curl -sS --max-time 20 -G "$SRV/tts" \
              --data-urlencode "text=$TXT" --data-urlencode "voice=$VOICE" \
              -o "$OUT" 2>"$PVLOG"
            if [ -s "$OUT" ]; then
              BYTES=$(wc -c < "$OUT" 2>/dev/null)
              play_local_http
              echo "{\"ok\":true,\"engine\":\"server\",\"voice\":\"$(json_escape "$VOICE")\",\"bytes\":${BYTES:-0},\"msg\":\"服务端已合成并播放（${BYTES:-0} 字节）\"}"
            else
              json_fail "服务端 TTS 无响应，检查 $SRV 是否在跑"
            fi
            ;;
          *)
            json_fail "未配置 TTS_SERVER，服务端档无法试听"
            ;;
        esac
        ;;
      *)
        T2=$(json_escape "$TXT")
        ubus call mibrain text_to_speech "{\"text\":\"$T2\",\"save\":0,\"play\":1,\"volume\":100}" >/dev/null 2>&1
        echo "{\"ok\":true,\"engine\":\"native\",\"voice\":\"小爱原生\",\"msg\":\"已交小爱原生朗读（音色由小米云端决定，与所选音色无关）\"}"
        ;;
    esac
    ;;

  *)
    json_fail "未知音乐操作: $ACTION"
    ;;
esac

cgi_cleanup
