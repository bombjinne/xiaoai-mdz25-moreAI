#!/bin/sh
# ============================================================
# memory.sh —— 小爱音箱长期记忆（纯 sh / 纯文本，无 sqlite）
#
# 设计约束：
#   1. 每个用户一个 txt：/data/memory/users/<uid>.md，一行一条
#   2. 单用户文件硬上限 MEMORY_USER_FILE_MAX（默认 8KB），条数上限 MEMORY_MAX_ITEMS
#   3. 写入走临时文件 + mv，掉电不会出现半截行
#   4. 说话人 ID 可插拔：固定值 / 外部命令 / 从 ASR 日志解析 / 默认 default
#   5. 模型在回答末尾输出 <remember>...</remember>，流过滤器在 TTS 之前剥离并落盘
#
# 由 native_first_client.sh source，也可单独测试：
#   MEMORY_HOME=/tmp/mtest sh -c '. ./memory.sh; memory_init; memory_add u1 "偏好简洁"; memory_load u1'
# ============================================================

MEMORY_HOME="${MEMORY_HOME:-/data/memory}"
MEMORY_USER_FILE_MAX="${MEMORY_USER_FILE_MAX:-8192}"
MEMORY_MAX_ITEMS="${MEMORY_MAX_ITEMS:-40}"
MEMORY_PROMPT_MAX="${MEMORY_PROMPT_MAX:-1600}"
MEMORY_FACT_MAX_CHARS="${MEMORY_FACT_MAX_CHARS:-200}"
MEMORY_USER_DEFAULT="${MEMORY_USER_DEFAULT:-default}"
MEMORY_USER_ID_MAX="${MEMORY_USER_ID_MAX:-64}"
MEMORY_SPEAKER_MODE="${MEMORY_SPEAKER_MODE:-auto}"   # auto | fixed
MEMORY_SPEAKER_ID="${MEMORY_SPEAKER_ID:-}"
MEMORY_SPEAKER_CMD="${MEMORY_SPEAKER_CMD:-}"
MEMORY_TAG_OPEN="${MEMORY_TAG_OPEN:-<remember>}"
MEMORY_TAG_CLOSE="${MEMORY_TAG_CLOSE:-</remember>}"
MEMORY_CAPTURE_FILE="${MEMORY_CAPTURE_FILE:-/tmp/native_first_memory_facts}"

MEMORY_USERS_DIR="$MEMORY_HOME/users"
MEMORY_SESSIONS_DIR="$MEMORY_HOME/sessions"
MEMORY_FILE=""
MEMORY_LAST_USER="$MEMORY_USER_DEFAULT"

# ---------- 基础工具 ----------
memory_id(){
    # 输出安全的用户/会话 ID；非法字符替换为 _，长度受限
    local s="$1" out="" i c
    [ -n "$s" ] || { printf '%s' "$MEMORY_USER_DEFAULT"; return 0; }
    i=0
    while [ "$i" -lt "${MEMORY_USER_ID_MAX:-64}" ] && [ "$i" -lt "${#s}" ]; do
        c=$(printf '%s' "$s" | cut -c "$((i+1))")
        case "$c" in
            [A-Za-z0-9_-]) out="$out$c" ;;
            *) out="${out}_" ;;
        esac
        i=$((i+1))
    done
    [ -n "$out" ] || out="$MEMORY_USER_DEFAULT"
    printf '%s' "$out"
}

memory_safe_dir(){
    local rest="$1" part path=""
    case "$rest" in /) return 1;; /*) rest=${rest#/};; *) return 1;; esac
    while [ -n "$rest" ]; do
        part=${rest%%/*}
        if [ "$rest" = "$part" ]; then rest=""; else rest=${rest#*/}; fi
        case "$part" in ''|.|..) return 1;; esac
        path="$path/$part"
        [ ! -L "$path" ] || return 1
    done
}

memory_init(){
    case "$MEMORY_HOME" in
        /*) memory_safe_dir "$MEMORY_HOME" || return 1 ;;
        *) return 1 ;;
    esac
    case "$MEMORY_USER_FILE_MAX" in ''|*[!0-9]*) return 1;; esac
    [ "$MEMORY_USER_FILE_MAX" -ge 1024 ] && [ "$MEMORY_USER_FILE_MAX" -le 1048576 ] || return 1
    if [ ! -d "$MEMORY_HOME" ]; then
        (umask 077; mkdir -p "$MEMORY_HOME") || return 1
    fi
    [ ! -L "$MEMORY_HOME" ] || return 1
    [ -d "$MEMORY_USERS_DIR" ] || (umask 077; mkdir -p "$MEMORY_USERS_DIR") || return 1
    [ -d "$MEMORY_SESSIONS_DIR" ] || (umask 077; mkdir -p "$MEMORY_SESSIONS_DIR") || return 1
    [ ! -L "$MEMORY_USERS_DIR" ] && [ ! -L "$MEMORY_SESSIONS_DIR" ] || return 1
    if [ ! -e "$MEMORY_HOME/.owner" ]; then
        printf 'NFMEM1\n' > "$MEMORY_HOME/.owner" || return 1
    fi
    [ "$(cat "$MEMORY_HOME/.owner" 2>/dev/null)" = "NFMEM1" ] || return 1
    return 0
}

memory_file_for(){
    local uid
    uid=$(memory_id "$1") || return 1
    memory_init || return 1
    MEMORY_FILE="$MEMORY_USERS_DIR/$uid.md"
    [ ! -L "$MEMORY_FILE" ] || return 1
    MEMORY_LAST_USER="$uid"
    printf '%s\n' "$MEMORY_FILE"
}

# ---------- 事实清洗 ----------
memory_clean_fact(){
    local today
    today=$(date '+%Y-%m-%d' 2>/dev/null); [ -n "$today" ] || today=1970-01-01
    LC_ALL=C awk -v lim="${MEMORY_FACT_MAX_CHARS:-200}" -v today="$today" '
    {
        gsub(/\r/,"",$0)
        gsub(/\t/," ",$0)
        gsub(/</,"［",$0); gsub(/>/,"］",$0)
        sub(/^[ \t]+/,"",$0); sub(/[ \t]+$/,"",$0)
        if (length($0)>lim) $0=substr($0,1,lim)
        if ($0!="") print $0
    }' | head -n 1
}

# ---------- 读写 ----------
memory_load(){
    # 输出纯文本条目（不含日期后缀的机器字段），供 system prompt 使用
    local uid file out
    out=$(memory_file_for "${1:-$MEMORY_USER_DEFAULT}") || return 1
    file="$out"
    [ -f "$file" ] || return 0
    LC_ALL=C awk -v cap="${MEMORY_PROMPT_MAX:-1600}" '
    {
        line=$0
        sub(/^- /,"",line)
        sub(/ \([0-9][0-9][0-9][0-9][-][0-9][0-9][-][0-9][0-9]\)$/,"",line)
        if (line=="") next
        if (used+length(line)+1>cap) exit
        print "- " line
        used+=length(line)+1
    }' "$file"
}

memory_add(){
    local uid="$1" fact="$2" file tmp clean now
    clean=$(printf '%s\n' "$fact" | memory_clean_fact)
    [ -n "$clean" ] || return 1
    file=$(memory_file_for "$uid") || return 1
    # 去重：同一事实已存在就不重复写
    if [ -f "$file" ]; then
        LC_ALL=C awk -v want="$clean" '
        {
            line=$0; sub(/^- /,"",line)
            sub(/ \([0-9][0-9][0-9][0-9][-][0-9][0-9][-][0-9][0-9]\)$/,"",line)
            if (line==want) hit=1
        } END { exit hit?0:1 }' "$file" && return 0
    fi
    now=$(date '+%Y-%m-%d' 2>/dev/null)
    [ -n "$now" ] || now=1970-01-01
    tmp=$(mktemp "$MEMORY_USERS_DIR/.memo.XXXXXX") || return 1
    if [ -s "$file" ] && ! cp "$file" "$tmp"; then rm -f "$tmp"; return 1; fi
    printf -- '- %s (%s)\n' "$clean" "$now" >> "$tmp" || { rm -f "$tmp"; return 1; }
    if ! memory_trim_file "$tmp"; then rm -f "$tmp"; return 1; fi
    if ! mv -f "$tmp" "$file"; then rm -f "$tmp"; return 1; fi
    return 0
}

memory_remove(){
    # 按序号（1 起）或子串删除
    local uid="$1" needle="$2" file tmp
    file=$(memory_file_for "$uid") || return 1
    [ -f "$file" ] || return 0
    tmp=$(mktemp "$MEMORY_USERS_DIR/.memo.XXXXXX") || return 1
    if LC_ALL=C awk -v needle="$needle" '
    {
        if (needle ~ /^[0-9]+$/ && NR==(needle+0)) next
        if (needle !~ /^[0-9]+$/ && index($0,needle)>0) next
        print
    }' "$file" > "$tmp"; then
        mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
    else
        rm -f "$tmp"; return 1
    fi
    return 0
}

memory_replace(){
    # 从 stdin 整体替换某用户记忆；面板用
    local uid="$1" file tmp today
    file=$(memory_file_for "$uid") || return 1
    tmp=$(mktemp "$MEMORY_USERS_DIR/.memo.XXXXXX") || return 1
    today=$(date '+%Y-%m-%d' 2>/dev/null); [ -n "$today" ] || today=1970-01-01
    LC_ALL=C awk -v lim="${MEMORY_FACT_MAX_CHARS:-200}" -v today="$today" '
    {
        gsub(/\r/,"",$0)
        sub(/^- /,"",$0)
        sub(/ \([0-9][0-9][0-9][0-9][-][0-9][0-9][-][0-9][0-9]\)$/,"",$0)
        gsub(/</,"［",$0); gsub(/>/,"］",$0)
        sub(/^[ \t]+/,"",$0); sub(/[ \t]+$/,"",$0)
        if ($0=="" || length($0)>lim) next
        print "- " $0 " (" today ")"
    }' > "$tmp" || { rm -f "$tmp"; return 1; }
    memory_trim_file "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
    return 0
}

memory_trim_file(){
    # 就地按 条数 + 字节数 裁剪，保留最新的条目
    local f="$1" tmp
    tmp=$(mktemp "$MEMORY_USERS_DIR/.trim.XXXXXX") || return 1
    LC_ALL=C awk -v cap="${MEMORY_USER_FILE_MAX:-8192}" -v max="${MEMORY_MAX_ITEMS:-40}" '
    { if ($0 ~ /^- /) lines[++n]=$0 }
    END {
        start=1
        while (n-start+1>max) start++
        bytes=0
        for (i=start;i<=n;i++) bytes+=length(lines[i])+1
        while (bytes>cap && start<n) { bytes-=length(lines[start])+1; start++ }
        for (i=start;i<=n;i++) if (length(lines[i])+1<=cap) print lines[i]
    }' "$f" > "$tmp" || { rm -f "$tmp"; return 1; }
    cat "$tmp" > "$f" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    return 0
}

memory_users(){
    memory_init || return 1
    ls -1 "$MEMORY_USERS_DIR"/*.md 2>/dev/null \
        | sed "s|.*/||; s|\.md$||" \
        | grep -v '^$' || printf '%s\n' "$MEMORY_USER_DEFAULT"
}

# ---------- 说话人 ----------
memory_speaker_from_text(){
    # 从一轮对话的原始 JSON 行里找说话人字段；找不到返回空
    # 支持 "speaker_id":"x" / "voiceprint_id":"x" / "person_id":"x" /
    #       "user_id":"x" / "uid":"x" / "speaker":{"id":"x"}
    local s
    s=$(printf '%s\n' "$1" | LC_ALL=C awk '
    {
        line=$0
        if (match(line, /"speaker_id"[[:space:]]*:[[:space:]]*"[^"]*"/)) { v=substr(line,RSTART,RLENGTH); sub(/^.*:[[:space:]]*"/,"",v); sub(/"$/,"",v); print v; exit }
        if (match(line, /"voiceprint_id"[[:space:]]*:[[:space:]]*"[^"]*"/)) { v=substr(line,RSTART,RLENGTH); sub(/^.*:[[:space:]]*"/,"",v); sub(/"$/,"",v); print v; exit }
        if (match(line, /"person_id"[[:space:]]*:[[:space:]]*"[^"]*"/)) { v=substr(line,RSTART,RLENGTH); sub(/^.*:[[:space:]]*"/,"",v); sub(/"$/,"",v); print v; exit }
        if (match(line, /"userId"[[:space:]]*:[[:space:]]*"[^"]*"/)) { v=substr(line,RSTART,RLENGTH); sub(/^.*:[[:space:]]*"/,"",v); sub(/"$/,"",v); print v; exit }
        if (match(line, /"user_id"[[:space:]]*:[[:space:]]*"[^"]*"/)) { v=substr(line,RSTART,RLENGTH); sub(/^.*:[[:space:]]*"/,"",v); sub(/"$/,"",v); print v; exit }
        if (match(line, /"speaker"[[:space:]]*:[[:space:]]*\{[^}]*"id"[[:space:]]*:[[:space:]]*"[^"]*"/)) {
            v=substr(line,RSTART,RLENGTH); sub(/^.*"id"[[:space:]]*:[[:space:]]*"/,"",v); sub(/"$/,"",v); print v; exit
        }
    }')
    [ -n "$s" ] || return 1
    memory_id "$s"
}

memory_resolve_user(){
    # $1 = 本轮对话原始日志（可为空），$2 = 会话ID（可为空）
    local uid="" sid="$2"
    case "$MEMORY_SPEAKER_MODE" in
        fixed)
            [ -n "$MEMORY_SPEAKER_ID" ] && uid=$(memory_id "$MEMORY_SPEAKER_ID")
            ;;
        auto)
            [ -n "$MEMORY_SPEAKER_CMD" ] && uid=$(eval "$MEMORY_SPEAKER_CMD" "$sid" 2>/dev/null | head -n 1)
            [ -n "$uid" ] || uid=$(memory_speaker_from_text "$1")
            ;;
    esac
    [ -n "$uid" ] || uid="$MEMORY_USER_DEFAULT"
    memory_id "$uid"
}

memory_session_user(){
    # 会话 → 用户映射（声纹这一轮没识别出来时沿用上一轮）
    local sid="$1" f
    sid=$(memory_id "$sid")
    [ -n "$sid" ] || { printf '%s' "$MEMORY_USER_DEFAULT"; return 0; }
    f="$MEMORY_SESSIONS_DIR/$sid.user"
    [ -s "$f" ] && { cat "$f"; return 0; }
    printf '%s' "$MEMORY_USER_DEFAULT"
}

memory_session_bind(){
    local sid="$1" uid="$2" f tmp
    sid=$(memory_id "$sid"); uid=$(memory_id "$uid")
    [ -n "$sid" ] || return 1
    memory_init || return 1
    f="$MEMORY_SESSIONS_DIR/$sid.user"
    tmp=$(mktemp "$MEMORY_SESSIONS_DIR/.sess.XXXXXX") || return 1
    printf '%s' "$uid" > "$tmp" && mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
    return 0
}

# ---------- System Prompt 片段 ----------
memory_prompt(){
    local facts
    [ "${MEMORY_ENABLED:-1}" = "1" ] || return 0
    facts=$(memory_load "$1") || return 0
    printf '%s' '你拥有跨会话的长期记忆。当用户说出长期有效的信息（身份、家庭成员、称呼、偏好、固定安排、重要约定）时，在回答末尾另起一行输出 <remember>一条简短事实</remember>；该标记不会被朗读，只用于记忆。每轮最多一条，只记用户明确说过的事实，不要编造，不要把临时问题当记忆。'
    if [ -n "$facts" ]; then
        printf '\n以下是该用户已记住的信息，回答时可自然使用，但不要逐条念出来：\n%s' "$facts"
    fi
}

# ---------- 流式标记过滤 ----------
# 从 stdin 读 LLM content 片段，stdout 输出剥离标记后的文本；
# 完整标记内容写入 $MEMORY_CAPTURE_FILE（每行一条），供调用方落盘。
memory_stream_filter(){
    local capture="$1"
    : > "$capture" 2>/dev/null || return 1
    LC_ALL=C awk -v cap="$capture" -v otag="$MEMORY_TAG_OPEN" -v ctag="$MEMORY_TAG_CLOSE" '
    function save_memory(t) {
        gsub(/\r/,"",t); gsub(/\n/," ",t)
        gsub(/^[ \t]+/,"",t); gsub(/[ \t]+$/,"",t)
        if (t=="") return
        if (length(t)>200) t=substr(t,1,200)
        print t >> cap
    }
    # buf 末尾若是 tag 的不完整前缀，保留下来等下一片
    function tail_hold(tag,    L,k) {
        L=length(buf)
        if (L>length(tag)-1) k=length(tag)-1; else k=L
        for (; k>=1; k--)
            if (substr(buf,L-k+1,k)==substr(tag,1,k)) return k
        return 0
    }
    BEGIN { inmem=0; mem="" }
    {
        buf=buf $0
        out=""
        while (length(buf)>0) {
            if (!inmem) {
                a=index(buf,otag)
                if (a>0) {
                    out=out substr(buf,1,a-1)
                    buf=substr(buf,a+length(otag))
                    inmem=1
                } else {
                    h=tail_hold(otag)
                    out=out substr(buf,1,length(buf)-h)
                    buf=substr(buf,length(buf)-h+1)
                    break
                }
            } else {
                b=index(buf,ctag)
                if (b>0) {
                    mem=mem substr(buf,1,b-1)
                    buf=substr(buf,b+length(ctag))
                    save_memory(mem)
                    mem=""
                    inmem=0
                } else {
                    h=tail_hold(ctag)
                    mem=mem substr(buf,1,length(buf)-h)
                    buf=substr(buf,length(buf)-h+1)
                    break
                }
            }
        }
        if (out!="") { print out; fflush() }
    }
    END {
        # 未闭合的标记：记忆内容整段丢弃，正文照常输出
        if (!inmem && buf!="") print buf
    }'
}

# ---------- 语音直写 ----------
memory_capture_voice_command(){
    # "记住：xxx" / "请记住 xxx" / "记一下：xxx" → 直接落盘，返回 0
    local text="$1" fact
    case "$text" in
        记住[:：]*|请记住*|记一下[:：]*)
            fact=$(printf '%s\n' "$text" \
                | sed -e 's/^请记住[[:space:]]*//' -e 's/^记住[:：][[:space:]]*//' -e 's/^记一下[:：][[:space:]]*//')
            fact=$(printf '%s\n' "$fact" | memory_clean_fact)
            [ -n "$fact" ] || return 1
            memory_add "$MEMORY_LAST_USER" "$fact"
            return 0
            ;;
    esac
    return 1
}
