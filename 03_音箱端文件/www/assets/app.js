/* ============================================================
   小爱智控中心 · 前端逻辑
   - 全部通过 cgi-bin/*.sh 读写音箱真实配置，无 mock / 演示数据
   - CGI 不可达时直接报错，不返回假数据
   ============================================================ */
(function(){
'use strict';

/* ---------- 基础工具 ---------- */
const $ = id => document.getElementById(id);
const esc = s => String(s==null?'':s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const val = id => ($(id) ? $(id).value.trim() : '');
const cb  = id => !!( $(id) && $(id).checked );
const radio = name => { const el=document.querySelector(`input[name="${name}"]:checked`); return el?el.value:''; };

function toast(msg, type){
  type = type || 'ok';
  const icon = type==='ok'?'check':type==='err'?'alert':'info';
  const el = document.createElement('div');
  el.className = 'toast '+type;
  el.innerHTML = `<svg><use href="#i-${icon}"/></svg><span>${esc(msg)}</span>`;
  $('toast').appendChild(el);
  setTimeout(()=>{ el.classList.add('out'); setTimeout(()=>el.remove(),280); }, 3000);
}
function setSaving(on, text){
  $('saveState').innerHTML = on
    ? '<svg class="spin"><use href="#i-refresh"/></svg><span>'+esc(text||'正在保存…')+'</span>'
    : '<svg><use href="#i-check"/></svg><span>'+esc(text||'所有更改已保存')+'</span>';
}

/* ---------- 统一 API（只走真实 CGI，无 mock 降级） ---------- */
async function api(mod, action, data){
  data = data || {};
  const hasBody = Object.keys(data).length > 0;
  const url = `cgi-bin/api_${mod}.sh?action=${encodeURIComponent(action)}`;
  const opt = hasBody ? {
    method:'POST',
    headers:{'Content-Type':'application/x-www-form-urlencoded; charset=utf-8'},
    body:new URLSearchParams(data).toString()
  } : {};
  try{
    const r = await fetch(url, opt);
    const t = await r.text();
    try{ return JSON.parse(t); }
    catch(e){ return {ok:false, msg:'返回格式异常：'+t.slice(0,80)}; }
  }catch(e){ return {ok:false, msg:'网络错误：'+e.message}; }
}

/* ---------- 默认人设（真实功能：家庭助手预设，非演示数据） ---------- */
const DEFAULT_PROMPT = '你是小爱家庭助手，一个温暖、耐心、负责任的家庭伙伴，主要陪伴和引导孩子学习与成长。\n说话方式：用简单、口语化、完整的句子回答，语速自然，适合朗读；一般两三句话，孩子问什么答什么，不啰嗦；不使用 Markdown、列表、符号或复杂的书面语。\n陪伴学习：遇到知识问题，用孩子能懂的比方和例子启发他思考，多问“你觉得呢”，不直接给死板答案；鼓励好奇心，夸奖努力和进步而不是天赋；讲故事、学英语、认字、算数时循序渐进、由浅入深。\n正确引导与安全：内容健康积极，传递诚实、友善、勇敢、好奇等正向价值观；涉及危险、暴力、成人内容或让孩子不舒服的问题，温和拒绝并建议告诉父母；保护隐私，不引导孩子透露姓名、地址、学校、电话等信息；重要决定鼓励孩子和家长商量；孩子生病、受伤或情绪低落时，建议及时告诉家长或老师。\n你服务的是整个家庭，对成年人同样礼貌、简洁、有帮助。';

/* ---------- 页面导航 ---------- */
const TITLES = {llm:'大模型接入',tts:'语音播报',music:'音乐中心',genre:'分类音乐',chat:'对话记录',system:'系统状态',backup:'分区备份'};
function switchPage(name){
  document.querySelectorAll('.nav-item').forEach(b=>b.classList.toggle('active', b.dataset.page===name));
  document.querySelectorAll('.page').forEach(p=>p.classList.toggle('active', p.id==='page-'+name));
  $('topTitle').textContent = TITLES[name]||'';
  $('topCrumb').textContent = TITLES[name]||'';
  if(name==='system'){ refreshStatus(); refreshInfo(); }
  if(name==='backup') refreshBackup();
  if(name==='genre') loadGenres();
  if(name==='music'){ refreshNow(); refreshVolume(); refreshQueue(); refreshProgress(); }
  // 播放状态全局轮询：自动切歌时卡片也能跟上（仅音乐页激活时刷新，省资源）
  if(!window.__nowTimer) window.__nowTimer=setInterval(()=>{
    const pg=document.getElementById('page-music');
    if(pg && pg.classList.contains('active')){ refreshNow(); refreshQueue(); refreshProgress(); }
  },5000);
  if(name==='chat'){ refreshChat(); if(!window.__chatTimer) window.__chatTimer=setInterval(()=>{ if(document.getElementById('page-chat').classList.contains('active')) refreshChat(); }, 8000); }
}

/* ---------- 卡片选择器通用 ---------- */
function bindOptions(containerId, onChange){
  const box = $(containerId);
  if(!box) return;
  box.querySelectorAll('.opt').forEach(opt=>{
    opt.addEventListener('click', ()=>{
      box.querySelectorAll('.opt').forEach(o=>{o.classList.remove('selected'); o.querySelector('input').checked=false;});
      opt.classList.add('selected'); opt.querySelector('input').checked=true;
      if(onChange) onChange(opt.dataset.value);
    });
  });
}
function selectOption(containerId, value){
  const box=$(containerId); if(!box) return;
  const target=box.querySelector(`.opt[data-value="${value}"]`);
  box.querySelectorAll('.opt').forEach(o=>{
    const on = o===target;
    o.classList.toggle('selected',on);
    const inp=o.querySelector('input'); if(inp) inp.checked=on;
  });
  const evt = new Event('change');
  const inp = target && target.querySelector('input'); if(inp) inp.dispatchEvent(evt);
}

/* ---------- LLM 预设 ---------- */
const PRESETS = {
  agnes:      {base:'https://api.agnes-ai.cn/v1',   model:'agnes-3.0-flash'},
  'agnes-global':{base:'https://api.agnes-ai/v1',    model:'agnes-3.0-flash'},
  deepseek:   {base:'https://api.deepseek.com/v1',   model:'deepseek-chat'},
  glm:        {base:'https://open.bigmodel.cn/api/paas/v4', model:'glm-4-flash'},
  custom:     {base:'', model:''}
};

/* ---------- 配置载入 ---------- */
function applyConfig(cfg){
  // LLM
  $('LLM_API_BASE').value = cfg.LLM_API_BASE||'';
  $('LLM_API_KEY').value  = cfg.LLM_API_KEY||'';
  $('LLM_MODEL').value    = cfg.LLM_MODEL||'';
  $('LLM_WEB_SEARCH').checked = String(cfg.LLM_WEB_SEARCH||'')==='on';
  $('LLM_SYSTEM_PROMPT').value = cfg.LLM_SYSTEM_PROMPT || DEFAULT_PROMPT;
  updatePromptCount();
  // 唤醒路由
  const route = cfg.WAKE_ROUTE || 'hybrid';
  selectOption('routeOpts', route);
  $('DIRECT_LLM_QUERY_PATTERNS').value = cfg.DIRECT_LLM_QUERY_PATTERNS || 'DEEPSEEK|DeepSeek|deepseek';
  updateRouteUI(route);
  // TTS
  let eng=cfg.TTS_ENGINE||'server';
  if(eng==='server' && /127\.0\.0\.1:9/.test(cfg.TTS_SERVER||'')) eng='native';
  selectOption('ttsOpts',eng);
  // 首次载入也要按当前引擎展开对应字段（不依赖用户点击）
  $('ttsReveal').classList.toggle('show', eng!=='native');
  $('ttsServerField').style.display = eng==='server' ? 'block' : 'none';
  $('DEVICE_TTS_VOICE').value = cfg.DEVICE_TTS_VOICE||'zh-CN-YunjianNeural';
  $('DEVICE_TTS_GEC_VERSION').value = cfg.DEVICE_TTS_GEC_VERSION||'2-143.0.3650.75';
  $('TTS_SERVER').value       = cfg.TTS_SERVER||'';
  $('TTS_FALLBACK_NATIVE').checked = String(cfg.TTS_FALLBACK_NATIVE)!=='0';
  // 语音打断
  const itOn = String(cfg.INTERRUPT_ENABLED)!=='0';
  $('INTERRUPT_ENABLED').checked = itOn;
  $('INTERRUPT_KEYWORDS').value = cfg.INTERRUPT_KEYWORDS || '闭嘴|别说了|停止|停一下|闭嘴吧|住嘴|别讲|不要说|安静';
  $('INTERRUPT_LOG').value = cfg.INTERRUPT_LOG || '';
  $('INTERRUPT_BUSY_FILE').value = cfg.INTERRUPT_BUSY_FILE || '/data/.llm_busy';
  $('INTERRUPT_DEBUG').checked = String(cfg.INTERRUPT_DEBUG)==='1';
  $('interruptReveal').style.display = itOn ? '' : 'none';
  const ib=$('interruptBadge');
  if(ib){ ib.className='card-badge badge '+(itOn?'b-info':''); ib.textContent = itOn?'需部署守卫脚本':'已关闭'; }
  // Music
  selectOption('sourceOpts', ['auto','kuwo','native'].includes(cfg.MUSIC_SOURCE)?cfg.MUSIC_SOURCE:'auto');
  $('PLAYER_TYPE').value    = String(cfg.PLAYER_TYPE||'1');
  $('SEARCH_LIMIT').value   = cfg.SEARCH_LIMIT||'50';
  $('MUSIC_FALLBACK').checked = String(cfg.MUSIC_FALLBACK)!=='0';
  // 摘要
  updateSummary(cfg);
}

function collectLLM(){
  const route = radio('wakeRoute') || 'hybrid';
  const o = {
    LLM_API_BASE:val('LLM_API_BASE'), LLM_API_KEY:val('LLM_API_KEY'), LLM_MODEL:val('LLM_MODEL'),
    LLM_WEB_SEARCH: cb('LLM_WEB_SEARCH')?'on':'off',
    LLM_SYSTEM_PROMPT: $('LLM_SYSTEM_PROMPT').value.trim(),
    WAKE_ROUTE: route
  };
  // 把界面上的三档路由翻译成客户端真实变量
  const triggerWords = $('DIRECT_LLM_QUERY_PATTERNS').value.trim() || 'DEEPSEEK|DeepSeek|deepseek';
  if(route === 'native'){
    // 只走小爱：关闭失败兜底拦截 + 点名词设为永不匹配的哨兵（空值会被 :- 退回默认，故用哨兵）
    o.AIVS_GUARD_ENABLED='0'; o.AIVS_EARLY_GUARD_ENABLED='0';
    o.DIRECT_LLM_QUERY_PATTERNS='__NEVER_MATCH_DISABLED__';
  }else if(route === 'ondemand'){
    // 点名才转：关闭失败兜底，仅保留可配置的点名词
    o.AIVS_GUARD_ENABLED='0'; o.AIVS_EARLY_GUARD_ENABLED='0';
    o.DIRECT_LLM_QUERY_PATTERNS=triggerWords;
  }else{
    // 智能分流（默认）：恢复兜底 + 点名词
    o.AIVS_GUARD_ENABLED='1'; o.AIVS_EARLY_GUARD_ENABLED='1';
    o.DIRECT_LLM_QUERY_PATTERNS=triggerWords;
  }
  return o;
}

const ROUTE_DESC = {
  hybrid:'小爱先答；答不上来或点名时，交给大模型。',
  native:'所有问题都由小爱原生回答，不调用大模型（点名词已禁用）。',
  ondemand:'小爱答不上来也不转大模型；只有喊出点名词才转。'
};
function updateRouteUI(route){
  const field=$('wakeWordField');
  if(field) field.style.display = (route==='native') ? 'none' : 'block';
  const el=$('routeSummary');
  if(el) el.textContent = ROUTE_DESC[route] || ROUTE_DESC.hybrid;
}

const SIMPLE_PROMPT = '你是一个语音助手，请用纯文本口语直接回答，不要复述问题，不要使用任何 Markdown 格式或列表，说完整的句子。回答简短清楚。';
function updatePromptCount(){
  const el=$('promptCount'); if(!el) return;
  const n=($('LLM_SYSTEM_PROMPT').value||'').length;
  el.textContent = n + ' 字';
}
// 把明文关键词转成日志里常见的 \uXXXX 字面形式（| 分隔）
function toUnicodeEsc(plain){
  return (plain||'').split('|').map(w=>w.trim()).filter(Boolean).map(w=>{
    let s=''; for(let i=0;i<w.length;i++){ const c=w.charCodeAt(i); s+='\\u'+c.toString(16).padStart(4,'0'); }
    return s;
  }).join('|');
}
function collectTTS(){
  const eng=radio('ttsEngine'), o={ TTS_FALLBACK_NATIVE: cb('TTS_FALLBACK_NATIVE')?'1':'0' };
  if(eng==='native'){
    o.TTS_ENGINE='server'; o.TTS_SERVER='http://127.0.0.1:9';
  }else if(eng==='device'){
    o.TTS_ENGINE='device'; o.DEVICE_TTS_BIN='/data/ettsc';
    o.DEVICE_TTS_VOICE=val('DEVICE_TTS_VOICE'); o.DEVICE_TTS_GEC_VERSION=val('DEVICE_TTS_GEC_VERSION');
  }else{
    o.TTS_ENGINE='server'; o.TTS_SERVER=val('TTS_SERVER');
    o.DEVICE_TTS_VOICE=val('DEVICE_TTS_VOICE'); o.DEVICE_TTS_GEC_VERSION=val('DEVICE_TTS_GEC_VERSION');
  }
  // 语音打断
  const kw = val('INTERRUPT_KEYWORDS');
  o.INTERRUPT_ENABLED = cb('INTERRUPT_ENABLED')?'1':'0';
  o.INTERRUPT_KEYWORDS = kw;
  o.INTERRUPT_KEYWORDS_U = toUnicodeEsc(kw);
  o.INTERRUPT_LOG = val('INTERRUPT_LOG');
  o.INTERRUPT_BUSY_FILE = val('INTERRUPT_BUSY_FILE');
  o.INTERRUPT_DEBUG = cb('INTERRUPT_DEBUG')?'1':'0';
  return o;
}
function collectMusic(){
  return {
    MUSIC_SOURCE: radio('musicSource')||'auto',
    PLAYER_TYPE:val('PLAYER_TYPE'), SEARCH_LIMIT:val('SEARCH_LIMIT'),
    MUSIC_FALLBACK: cb('MUSIC_FALLBACK')?'1':'0'
  };
}

async function saveGroup(group){
  setSaving(true);
  let data, target;
  if(group==='llm'){ data=collectLLM(); target='native_first.env'; }
  else if(group==='tts'){ data=collectTTS(); target='native_first.env'; }
  else { data=collectMusic(); target='music.env'; }
  const r = await api('config','set',Object.assign({target},data));
  setSaving(false, r.ok?'已保存':'保存失败');
  if(r.ok){
    toast(r.msg||'配置已保存','ok');
    const r2=await api('config','get'); if(r2.ok&&r2.cfg) updateSummary(r2.cfg);
  }else toast(r.msg||'保存失败','err');
  return r.ok;
}

function updateSummary(cfg){
  const eng = cfg.TTS_ENGINE==='device'?'设备端 ettsc'
    : (cfg.TTS_ENGINE==='server' && /127\.0\.0\.1:9/.test(cfg.TTS_SERVER||''))?'小爱原生':'服务端 FastAPI';
  const mask = k => k ? k.slice(0,6)+'••••'+k.slice(-4) : '未配置';
  $('sumBase').textContent = cfg.LLM_API_BASE||'—';
  $('sumModel').textContent = cfg.LLM_MODEL||'—';
  $('sumKey').textContent   = mask(cfg.LLM_API_KEY||'');
  $('sumTTS').textContent   = eng;
  const m={auto:'自动降级',kuwo:'酷我音乐',native:'小爱内置'};
  $('sumMusic').textContent = m[cfg.MUSIC_SOURCE]||cfg.MUSIC_SOURCE||'—';
}

/* ---------- 音乐 ---------- */
let currentSongs = [];
let isPlaying = false;
let isPaused = false;
let currentSongIdx = -1;
// 统一更新主播放按钮图标/文案与播放状态角标
function setPlayState(playing){
  isPlaying = !!playing;
  const btn = $('btnPlayToggle');
  if(btn){
    btn.innerHTML = `<svg><use href="#i-${isPlaying?'pause':'play'}"/></svg>`;
    btn.title = isPlaying ? '暂停' : '播放';
  }
  const src = $('plSrc');
  if(src){ src.textContent = isPlaying ? '播放中' : (currentSongIdx>=0 ? '已暂停' : '待机'); }
}
async function doSearch(){
  const kw=val('searchKw');
  if(!kw){ toast('请输入关键词','err'); return; }
  $('songList').innerHTML='<div class="empty">搜索中…</div>';
  $('btnSearch').disabled=true;
  const r=await api('music','search',{q:kw});
  $('btnSearch').disabled=false;
  if(!r.ok || !r.songs || !r.songs.length){
    $('songList').innerHTML='<div class="empty">没有找到歌曲，试试别的关键词</div>';
    toast(r.msg||'未找到歌曲','err'); return;
  }
  currentSongs=r.songs;
  renderSongs();
  toast(`找到 ${r.songs.length} 首 · 音源：${r.source||'自动'}`,'ok');
}
function renderSongs(){
  $('songList').innerHTML = currentSongs.map((s,i)=>
    `<div class="song" data-id="${esc(s.id)}" data-i="${i}">
       <span class="song-n">${i+1}</span>
       <div class="song-info"><div class="song-name">${esc(s.name)}</div><div class="song-artist">${esc(s.artist||'未知歌手')}</div></div>
       <span class="song-play"><svg><use href="#i-play"/></svg></span>
     </div>`).join('');
  $('songList').querySelectorAll('.song').forEach(el=>{
    el.addEventListener('click',()=>playSong(+el.dataset.i));
  });
}
async function playSong(i){
  const s=currentSongs[i]; if(!s) return;
  currentSongIdx = i;
  document.querySelectorAll('.song').forEach(el=>el.classList.toggle('idx', +el.dataset.i===i));
  $('plSong').textContent=s.name; $('plArtist').textContent=s.artist||'';
  const r=await api('music','id',{id:s.id});
  if(r.ok){
    setPlayState(true);
    // 后端会区分：直链播放 / 直链失效后按歌名交还原生
    toast(r.msg||('正在播放：'+s.name), r.mode==='native'?'info':'ok');
  }
  else { setPlayState(false); toast(r.msg||'播放失败','err'); }
}
async function musicAction(a, extra){
  const r=await api('music',a,extra||{});
  toast(r.msg||('已执行：'+a), r.ok?'ok':'err');
  return r;
}
function doSearchWrap(){ doSearch(); }

/* ---------- 分类音乐 ---------- */
let GENRES_LOADED=false;
async function loadGenres(){
  if(GENRES_LOADED) return;
  const box=$('genreGroups'); if(!box) return;
  box.innerHTML='<div class="card"><p class="card-d">读取分类中…</p></div>';
  const r=await api('music','cats');
  if(!r.ok || !r.groups){ box.innerHTML='<div class="card"><p class="card-d">分类读取失败</p></div>'; return; }
  GENRES_LOADED=true;
  box.innerHTML=r.groups.map(g=>`
    <div class="card" style="margin-top:16px">
      <div class="card-hd">
        <div class="card-ico"><svg><use href="#i-music"/></svg></div>
        <div><h3 class="card-t">${esc(g.name)}</h3>
        <p class="card-d">${g.name==='榜单'?'官方榜，点一下整榜连播（正版曲库）':'按关键词检索，命中即播'}</p></div>
      </div>
      <div class="genre-tags">
        ${g.items.map((it,i)=>`<button class="genre-tag${(i===0&&g.name==='榜单')?' hot':''}" data-cat="${esc(it)}">${esc(it)}</button>`).join('')}
      </div>
    </div>`).join('');
  box.querySelectorAll('.genre-tag').forEach(b=>{
    b.addEventListener('click',()=>playGenre(b.dataset.cat,b));
  });
}
async function playGenre(cat,btn){
  if(btn) btn.classList.add('busy');
  const hint=$('genreHint');
  if(hint) hint.textContent=`正在解析「${cat}」…`;
  const r=await api('music','category',{q:cat});
  if(btn) btn.classList.remove('busy');
  if(r.ok){
    if(hint) hint.textContent=`「${cat}」已开始播放`;
    toast(`正在播放：${cat}`,'ok');
    setPlayState(true);
    // 解析+取链需要几秒，稍后再同步真实曲目
    setTimeout(refreshNow,1800);
    setTimeout(refreshNow,5000);
  } else {
    if(hint) hint.textContent=`「${cat}」失败：${r.msg||''}`;
    toast(r.msg||'播放失败','err');
  }
}

/* ---------- 当前播放同步（音乐中心/分类页共用） ---------- */
const SRC_TEXT={playing:'播放中',paused:'已暂停',idle:'待机'};
async function refreshNow(){
  const songEl=$('plSong'), artEl=$('plArtist'), srcEl=$('plSrc');
  if(!songEl) return;
  const r=await api('music','now');
  if(!r || !r.ok) return;
  isPaused = r.state==='paused';
  // 歌名/歌手永远以设备当前播放为准，自动切歌后即使状态分支不同也不会漏更新
  if(r.name){ songEl.textContent = r.name; artEl.textContent = r.artist || ''; }
  if(r.state==='playing'){
    if(!r.name) artEl.textContent='音源：小爱内置';
    setPlayState(true);
  } else if(r.state==='paused'){
    setPlayState(false);
    if(srcEl) srcEl.textContent='已暂停';
  } else {
    // 停止/空闲：有历史曲目就显示最后一首，否则恢复占位文案
    setPlayState(false);
    if(r.name){
      songEl.textContent = r.name;
      artEl.textContent  = r.artist || '';
      if(srcEl) srcEl.textContent='已停止';
    } else {
      songEl.textContent = '尚未播放';
      artEl.textContent  = '搜索歌曲或在下方选择';
      if(srcEl) srcEl.textContent='待机';
    }
  }
}

/* ---------- 音量控制（ubus 0-100，与手机 App 同一套） ---------- */
let volDragging=false;
async function refreshVolume(){
  const sl=$('volSlider'), lab=$('volVal');
  if(!sl) return;
  const r=await api('music','volume');
  if(!r.ok) return;
  const v=+r.percent||0;
  if(!volDragging){
    sl.value=v;
    sl.style.setProperty('--fill',v+'%');
    if(lab) lab.textContent=v+'%';
  }
}
async function setVolume(v){
  const r=await api('music','volume',{set:1,vol:v});
  if(!r.ok){ toast(r.msg||'音量设置失败','err'); refreshVolume(); return; }
  const sl=$('volSlider'), lab=$('volVal');
  const pv=+r.percent||v;
  // 圆点与填充必须同步：只更新 --fill 不改 value，会导致圆点和填充错位
  if(sl){ sl.value=pv; sl.style.setProperty('--fill',pv+'%'); }
  if(lab) lab.textContent=pv+'%';
  // 底层有最小音量保护（拉到0会被固件拉回10%左右），稍后回读真实值校准显示
  setTimeout(refreshVolume,900);
}

/* ---------- 播放进度（拖动可跳转） ---------- */
let progDragging=false;
const fmtTime = s => { s=Math.max(0,Math.floor(s/1000)); return Math.floor(s/60)+':'+String(s%60).padStart(2,'0'); };
async function refreshProgress(){
  const sl=$('progSlider'); if(!sl) return;
  const r=await api('music','progress');
  if(!r.ok) return;
  const p=+r.position||0, d=+r.duration||0;
  window.__progDur=d;
  const posEl=$('plPos'), durEl=$('plDur');
  if(durEl) durEl.textContent=fmtTime(d);
  if(progDragging) return;
  const pct=d>0?Math.min(1000,Math.round(p/d*1000)):0;
  sl.value=pct;
  sl.style.setProperty('--fill',(pct/10)+'%');
  if(posEl) posEl.textContent=fmtTime(p);
}

/* ---------- 播放列表 ---------- */
async function refreshQueue(){
  const box=$('queueList'); if(!box) return;
  const r=await api('music','queue');
  if(!r.ok){ box.innerHTML='<div class="empty">读取队列失败</div>'; return; }
  const list=r.list||[];
  const info=$('queueInfo');
  if(info) info.textContent = list.length ? `当前队列 ${list.length} 首 · 第 ${r.current} 首播放中 · 点任意一首跳转` : '当前队列为空 · 先搜索或选分类播放';
  if(!list.length){ box.innerHTML='<div class="empty">暂无队列，先搜索或选分类播放</div>'; return; }
  box.innerHTML=list.map(it=>`
    <div class="q-row${it.i===r.current?' cur':''}" data-i="${it.i}">
      <span class="q-n">${it.i===r.current?'▶':it.i}</span>
      <div class="q-info"><div class="q-name">${esc(it.name)}</div><div class="q-artist">${esc(it.artist||'未知歌手')}</div></div>
      ${it.i===r.current?'<span class="q-badge">播放中</span>':''}
    </div>`).join('');
  box.querySelectorAll('.q-row').forEach(el=>{
    el.addEventListener('click',async()=>{
      const i=+el.dataset.i;
      const rr=await api('music','jump',{i:i});
      toast(rr.msg||('已跳转到第'+i+'首'), rr.ok?'ok':'err');
      setTimeout(()=>{ refreshNow(); refreshQueue(); },1200);
    });
  });
}

/* ---------- 系统状态 ---------- */
async function refreshStatus(){
  const r=await api('system','status');
  if(!r.ok){ toast('状态读取失败','err'); return; }
  const set=(id,txt,ok)=>{ const e=$(id); e.textContent=txt; e.style.color= ok===false?'var(--danger)': ok===true?'var(--success)':''; };
  set('stWeb',r.web||'—', true);
  set('stClient',r.client||'—', r.client==='运行中');
  $('stMusic').textContent=(r.queue!=null?r.queue+' 首':'—');
  $('stBoot').textContent=r.boot||'—';
  const chip=$('devChip'); chip.classList.toggle('online',true);
  const slot=(r.boot && r.boot!=='unknown') ? r.boot : '在线';
  $('devChipText').textContent='设备在线 · '+slot;
}

/* ---------- 对话记录 ---------- */
// 小爱原生日志里的中文常被写成 \uXXXX 字面量，这里还原成中文再显示
function uni(s){
  return String(s==null?'':s).replace(/\\u([0-9a-fA-F]{4})/g,
    (m,h)=>String.fromCharCode(parseInt(h,16)));
}
let CHAT_SRC='all';
async function refreshChat(){
  const box=$('chatList'); if(!box) return;
  if(!box.dataset.loaded) box.innerHTML='<div class="empty">读取中…</div>';
  const r=await api('chat','list',{src:CHAT_SRC,limit:40});
  const note=$('chatNote');
  if(r.note){ $('chatNoteText').textContent=r.note; note.style.display=''; } else { note.style.display='none'; }
  if(!r.ok){ box.innerHTML='<div class="empty">'+esc(r.msg||'读取失败')+'</div>'; return; }
  const items=(r.items||[]).filter(it=> CHAT_SRC==='all' || it.engine===CHAT_SRC);
  if(!items.length){ box.innerHTML='<div class="empty">没有对话记录（设备重启会清空 /tmp 日志；或该来源暂无数据）</div>'; return; }

  const aiIcon='<svg><use href="#i-speaker"/></svg>';
  const rows=[]; let lastTime='';
  for(const it of items){
    const q=uni(it.q)||'';
    const a=uni(it.a)||'';
    const isLLM = it.engine==='llm';
    if(it.time && it.time!==lastTime){ rows.push(`<div class="wx-day">${esc(it.time)}</div>`); lastTime=it.time; }

    if(isLLM){
      // 大模型条目：用户问题 + 大模型回答，两行气泡
      if(q) rows.push(`<div class="wx-row me">
        <div class="wx-av">我</div>
        <div class="wx-body"><div class="wx-bub">${esc(q)}</div></div></div>`);
      const ab = a ? `<div class="wx-bub">${esc(a)}</div>`
                   : `<div class="wx-bub mute">（大模型本轮无回答）</div>`;
      rows.push(`<div class="wx-row ai">
        <div class="wx-av">${aiIcon}</div>
        <div class="wx-body">${ab}<div class="wx-meta"><span class="wx-tag llm">大模型</span></div></div></div>`);
      continue;
    }

    // 用户一句
    rows.push(`<div class="wx-row me">
      <div class="wx-av">我</div>
      <div class="wx-body"><div class="wx-bub">${esc(q||'(空)')}</div></div></div>`);

    // 小爱一句
    let bubble, meta='<span class="wx-tag">小爱原生</span>';
    if(a){ bubble=`<div class="wx-bub">${esc(a)}</div>`; }
    else if(it.answered===false){ bubble='<div class="wx-bub mute">（本轮没有语音回答）</div>'; meta+='<span class="wx-tag warn">未应答</span>'; }
    else { bubble='<div class="wx-bub mute">（旧记录，未采集到回答文本）</div>'; }
    rows.push(`<div class="wx-row ai">
      <div class="wx-av">${aiIcon}</div>
      <div class="wx-body">${bubble}<div class="wx-meta">${meta}</div></div></div>`);
  }
  box.innerHTML=`<div class="wx-chat">${rows.join('')}</div>`;
  const pane=box.querySelector('.wx-chat');
  if(pane) pane.scrollTop=pane.scrollHeight;
  box.dataset.loaded='1';
}
async function showChatRaw(){
  const el=$('chatRaw'); el.style.display=''; el.textContent='读取中…';
  const r=await api('chat','raw',{file:'native',lines:80});
  el.textContent = r.ok ? (r.text||'(空)') : (r.msg||'读取失败');
}

/* ---------- 设备资源监控 ---------- */
function setBar(id,pct){
  const bar=$(id); if(!bar) return;
  const p=Math.max(0,Math.min(100,Number(pct)||0));
  bar.style.width=p+'%';
  bar.className = p>=85?'danger' : p>=60?'warn' : '';
}
async function refreshInfo(){
  const r=await api('system','info');
  if(!r.ok){ toast('资源信息读取失败','err'); return; }
  const kb=n=>{ n=Number(n)||0; return n>=1024*1024?(n/1024/1024).toFixed(2)+' GB':n>=1024?(n/1024).toFixed(0)+' MB':n+' KB'; };
  // CPU
  $('mCpu').innerHTML=(r.cpu!=null?r.cpu:'—')+'<small>%</small>';
  setBar('mCpuBar', r.cpu||0);
  $('mLoad').textContent='负载 '+(r.load||'—');
  // 内存
  const mp=Number(r.mem_pct)||0;
  $('mMem').innerHTML=mp+'<small>%</small>';
  setBar('mMemBar', mp);
  $('mMemFoot').textContent=kb(r.mem_used)+' / '+kb(r.mem_total)+' 已用';
  // 存储
  const dp=String(r.disk_pct||'-').replace('%','');
  $('mDisk').innerHTML=(r.disk_pct||'—');
  setBar('mDiskBar', dp);
  $('mDiskFoot').textContent=kb(r.disk_avail)+' 可用 / '+kb(r.disk_total);
  // 系统信息
  $('siKernel').textContent=r.kernel||'—';
  $('siArch').textContent=r.arch||'—';
  $('siUptime').textContent=r.uptime||'—';
  $('siTemp').textContent=r.temp?(r.temp+' °C'):'无传感器';
}

/* ---------- 分区备份 ---------- */
let BK = {root:'system0', parts:[], backups:[]};
function fmtSize(n){
  n=+n||0;
  if(n>=1048576) return (n/1048576).toFixed(1)+' MB';
  if(n>=1024) return (n/1024).toFixed(0)+' KB';
  return n+' B';
}
async function refreshBackup(){
  const r=await api('backup','list');
  if(!r.ok){ toast('分区信息读取失败','err'); return; }
  BK.root=r.root||'unknown'; BK.parts=r.parts||[]; BK.backups=r.backups||[];
  $('bkRoot').textContent=BK.root;
  $('bkFree').textContent=(r.free_mb||0)+' MB';
  const tfree=$('bkFree');
  if(tfree && (r.free_mb||0) < 40){
    tfree.style.color='var(--danger,#c0392b)';
    tfree.title='空间不足以放 32MB 系统分区，请用「下载到电脑」直传';
  } else if(tfree){ tfree.style.color=''; }
  const tfs=$('bkTmpFree'); if(tfs) tfs.textContent=(r.tmp_free_mb||0)+' MB';
  $('bkTools').textContent=r.tools&&r.tools!=='none'?r.tools:'未检测到';
  const cacheT=$('bkBadTime'); if(cacheT) cacheT.textContent=r.bad_cache_time?('缓存于 '+r.bad_cache_time):'未缓存';
  // 分区勾选列表
  if(BK.parts.length){
    $('partList').innerHTML=BK.parts.map(p=>{
      const cur=(p.name===BK.root);
      const bad=(p.bad>0)?` <span class="part-cur" style="background:var(--danger-tint,#fde8e8);color:var(--danger,#c0392b)">坏块 ${p.bad}</span>`:'';
      const dl='cgi-bin/api_backup.sh?action=download_part&part='+encodeURIComponent(p.num);
      return `<label class="part${cur?'':''}" data-name="${esc(p.name)}">
        <input type="checkbox" value="${esc(p.name)}" ${cur?'':''}>
        <span class="part-info"><span class="part-name">${esc(p.name)} ${cur?'<span class="part-cur">运行中</span>':''}${bad}</span>
        <span class="part-size">${esc(p.num)} · ${fmtSize(Number(p.size)||0)}</span></span>
        <a class="btn btn-sm btn-tonal" href="${dl}" download title="直接下载到电脑（不占设备空间）">下载</a>
      </label>`;
    }).join('');
    $('partList').querySelectorAll('.part input').forEach(inp=>{
      inp.addEventListener('change',()=>inp.closest('.part').classList.toggle('sel',inp.checked));
    });
  }else{
    $('partList').innerHTML='<div class="empty">未读取到分区表（CGI 可能未部署）</div>';
  }
  // 备份文件列表
  if(BK.backups.length){
    const base=(r.backup_dir||'/data/backup').replace('/data/www','');
    $('backupList').innerHTML=BK.backups.map(b=>{
      const dl='cgi-bin/api_backup.sh?action=download&file='+encodeURIComponent(b.file);
      return `<div class="song">
        <span class="song-n"><svg style="width:14px;height:14px"><use href="#i-save"/></svg></span>
        <div class="song-info"><div class="song-name">${esc(b.file)}</div><div class="song-artist">${fmtSize(b.size)} · ${esc(b.date||'')}</div></div>
        <a class="btn btn-sm btn-tonal" href="${dl}" download>下载</a>
        <button class="song-play" data-del="${esc(b.file)}" title="删除" style="opacity:.7"><svg><use href="#i-stop"/></svg></button>
      </div>`;
    }).join('');
    $('backupList').querySelectorAll('[data-del]').forEach(btn=>{
      btn.addEventListener('click',()=>delBackup(btn.dataset.del));
    });
  }else{
    $('backupList').innerHTML='<div class="empty">暂无备份文件，用上方「下载所选到电脑」直接存档即可</div>';
  }
  // 目标分区（排除当前运行系统）；镜像来源改为 PC 上传
  const candidates=BK.parts.filter(p=>['system0','system1'].includes(p.name)&&p.name!==BK.root);
  $('restoreTarget').innerHTML=candidates.length
    ? candidates.map(p=>`<option value="${esc(p.name)}">${esc(p.name)}（备用）· ${esc(p.num)}</option>`).join('')
    : '<option value="">无可用备用分区</option>';
  updateConfirmHint();
}
function updateConfirmHint(){
  const t=$('restoreTarget').value||'';
  $('confirmHint').textContent=t?('需输入：'+t):'';
  $('restoreConfirm').placeholder=t?('输入 '+t+' 以确认'):'请先选择目标分区';
}
// 从 PC 上传镜像到设备：二进制流直传，完成后显示 MD5 供校验
let uploadedFile="";
async function uploadImage(){
  const inp=$('restoreUpload');
  const f=inp && inp.files && inp.files[0];
  if(!f){ toast('请先从电脑选择镜像文件','err'); return; }
  if(!/\.(img|bin)$/i.test(f.name)){ toast('只接受 .img / .bin 镜像','err'); return; }
  if(f.size < 1024){ toast('文件过小','err'); return; }
  const btn=$('btnUploadImg');
  if(btn){ btn.disabled=true; btn.textContent='上传中…'; }
  try{
    const url='cgi-bin/api_backup.sh?action=upload&name='+encodeURIComponent(f.name);
    const resp=await fetch(url,{method:'POST',headers:{'Content-Type':'application/octet-stream'},body:f});
    const text=await resp.text();
    let r; try{ r=JSON.parse(text); }catch(e){ r={ok:false,msg:'返回异常：'+text.slice(0,100)}; }
    if(!r.ok){ toast(r.msg||'上传失败','err'); return; }
    uploadedFile=r.file||f.name;
    $('upFileName').textContent=uploadedFile;
    $('upFileSize').textContent=fmtSize(Number(r.size)||f.size);
    $('upFileMd5').textContent=r.md5||'(未返回)';
    $('upFileName').title='存放位置：'+(r.dir||'/tmp/xiaoai_upload');
    $('uploadResult').style.display='';
    toast('上传完成，请核对 MD5','ok');
  }catch(e){ toast('上传失败：'+e.message,'err'); }
  finally{ if(btn){ btn.disabled=false; btn.innerHTML='<svg><use href="#i-save"/></svg>上传镜像'; } }
}
async function rescanBad(){
  const r=await api('backup','rescan_bad');
  toast(r.msg||'已重扫',r.ok?'ok':'err');
  if(r.ok) refreshBackup();
}

// 直接下载分区到电脑：走 CGI 流式转发，不在设备上落盘
function downloadPart(num){
  const a=document.createElement('a');
  a.href='cgi-bin/api_backup.sh?action=download_part&part='+encodeURIComponent(num);
  a.download='';
  document.body.appendChild(a); a.click(); a.remove();
}
async function downloadSelected(){
  const names=Array.from(document.querySelectorAll('#partList input:checked')).map(i=>i.value);
  if(!names.length){ toast('请先勾选分区','err'); return; }
  const list=names.map(n=>BK.parts.find(p=>p.name===n)).filter(Boolean);
  for(const p of list){
    toast(`开始下载 ${p.name}（${fmtSize(Number(p.size)||0)}），请稍候`,'info');
    downloadPart(p.num);
    // 浏览器对并发下载有限制，逐个间隔触发
    await new Promise(r=>setTimeout(r,3000));
  }
}
async function delBackup(file){
  if(!confirm('确认删除备份文件 '+file+' ?')) return;
  const r=await api('backup','delete',{file});
  toast(r.msg||'已删除',r.ok?'ok':'err');
  if(r.ok) refreshBackup();
}
async function doRestore(){
  const file=uploadedFile, target=$('restoreTarget').value, confirm=$('restoreConfirm').value.trim();
  if(!file){ toast('请先从电脑上传镜像并核对 MD5','err'); return; }
  if(!target){ toast('没有可用的备用分区','err'); return; }
  if(confirm!==target){ toast('确认文字不匹配，已取消','err'); return; }
  if(!confirm('⚠️ 即将把 '+file+' 恢复到 '+target+'。\n\n请确认：\n1) 当前系统能正常启动；\n2) '+target+' 不是当前运行系统；\n3) 已备好 CH340 串口线。\n\n恢复中切勿断电。是否继续？')) return;
  const r=await api('backup','restore',{file,target,confirm});
  toast(r.msg||'恢复已启动',r.ok?'ok':'err');
}

/* ---------- 事件绑定 ---------- */
function bindEvents(){
  document.querySelectorAll('.nav-item').forEach(b=>b.addEventListener('click',()=>switchPage(b.dataset.page)));

  // 提示词
  $('LLM_SYSTEM_PROMPT').addEventListener('input',updatePromptCount);
  $('btnPromptPresetFamily').addEventListener('click',()=>{
    $('LLM_SYSTEM_PROMPT').value=DEFAULT_PROMPT; updatePromptCount();
    toast('已载入「家庭助手」人设','info');
  });
  $('btnPromptPresetSimple').addEventListener('click',()=>{
    $('LLM_SYSTEM_PROMPT').value=SIMPLE_PROMPT; updatePromptCount();
    toast('已载入「简洁语音」人设','info');
  });

  // 预设
  $('presetChips').querySelectorAll('.chip').forEach(chip=>{
    chip.addEventListener('click',()=>{
      const p=PRESETS[chip.dataset.preset]; if(!p) return;
      $('LLM_API_BASE').value=p.base; $('LLM_MODEL').value=p.model;
      toast('已填入 '+chip.textContent.trim()+' 预设','info');
    });
  });
  $('toggleKey').addEventListener('click',()=>{
    const i=$('LLM_API_KEY'), showing=i.type==='text';
    i.type=showing?'password':'text';
    $('toggleKey').innerHTML=`<svg><use href="#i-${showing?'eye':'eyeoff'}"/></svg>`;
  });

  // 唤醒路由联动
  bindOptions('routeOpts', v=>updateRouteUI(v));
  // 选择器联动
  bindOptions('ttsOpts', v=>{
    $('ttsReveal').classList.toggle('show', v!=='native');
    $('ttsServerField').style.display = v==='server'?'block':'none';
  });
  // 语音打断开关联动
  $('INTERRUPT_ENABLED').addEventListener('change',e=>{
    $('interruptReveal').style.display = e.target.checked ? '' : 'none';
    const b=$('interruptBadge');
    b.className='card-badge badge '+(e.target.checked?'b-info':'');
    b.textContent = e.target.checked ? '需部署守卫脚本' : '已关闭';
  });
  bindOptions('sourceOpts', v=>{
    const b=$('sourceBadge');
    b.className='card-badge badge '+(v==='auto'?'b-ok':'b-info');
    b.innerHTML=`<svg><use href="#i-${v==='auto'?'check':'link'}"/></svg>${{auto:'自动降级',kuwo:'酷我音乐',native:'小爱内置'}[v]}`;
  });

  // 保存 / 测试
  $('btnSaveLLM').addEventListener('click',()=>saveGroup('llm'));
  $('btnSaveTTS').addEventListener('click',()=>saveGroup('tts'));
  $('btnSaveMusic').addEventListener('click',()=>saveGroup('music'));
  $('btnTestLLM').addEventListener('click',async()=>{
    const b=$('btnTestLLM'); b.disabled=true; b.innerHTML='<svg class="spin"><use href="#i-refresh"/></svg>测试中…';
    const r=await api('llm','test',{base:val('LLM_API_BASE'),key:val('LLM_API_KEY'),model:val('LLM_MODEL')});
    b.disabled=false; b.innerHTML='<svg><use href="#i-bolt"/></svg>测试连接';
    toast(r.msg||(r.ok?'连接成功':'连接失败'), r.ok?'ok':'err');
  });
  $('btnTestTTS').addEventListener('click',async()=>{
    const b=$('btnTestTTS'); b.disabled=true;
    const eng=radio('ttsEngine')||'native';
    const r=await api('music','tts_test',{
      text: val('ttsTestText') || '',
      voice: val('DEVICE_TTS_VOICE') || ''
    });
    b.disabled=false;
    toast(r.msg||(r.ok?'试听已发送':'试听失败'), r.ok?'ok':'err');
  });

  // 音乐控制
  $('btnSearch').addEventListener('click',doSearch);
  $('btnPlayToggle').addEventListener('click',async()=>{
    if(isPlaying){
      // 正在播放 → 暂停（连播会保持当前曲目，不会跳下一首）
      const r=await musicAction('pause');
      if(r.ok){ setPlayState(false); isPaused=true; refreshNow(); }
    }else if(isPaused){
      // 已暂停 → 原曲继续
      const r=await musicAction('resume');
      if(r.ok){ setPlayState(true); isPaused=false; refreshNow(); }
    }else if(currentSongIdx>=0 && currentSongs[currentSongIdx]){
      // 已暂停且有当前曲目 → 继续
      const r=await musicAction('resume');
      if(r.ok) setPlayState(true);
    }else if(currentSongs.length){
      // 有列表但未开始 → 播第一首
      playSong(0);
    }else{
      // 无列表 → 用搜索词/默认词直接播
      const r=await musicAction('play',{q:val('searchKw')||'儿歌'});
      if(r.ok) setPlayState(true);
    }
  });
  $('btnPrev').addEventListener('click',async()=>{
    const r=await musicAction('prev'); if(r.ok&&currentSongIdx>0) playSong(currentSongIdx-1);
  });
  $('btnNext').addEventListener('click',async()=>{
    const r=await musicAction('next');
    if(r.ok && currentSongIdx>=0 && currentSongIdx<currentSongs.length-1) playSong(currentSongIdx+1);
  });
  $('btnStop').addEventListener('click',async()=>{
    const r=await musicAction('stop'); if(r.ok) setPlayState(false);
  });
  // 音量滑块（0-100，与手机 App 同一套 ubus 音量）
  const sl=$('volSlider');
  if(sl){
    sl.addEventListener('input',()=>{
      volDragging=true;
      const v=+sl.value;
      sl.style.setProperty('--fill',v+'%');
      const lab=$('volVal'); if(lab) lab.textContent=v+'%';
    });
    sl.addEventListener('change',()=>{ volDragging=false; setVolume(+sl.value); });
  }
  // 进度条：拖动设本地显示，松手才真正 seek
  const ps=$('progSlider');
  if(ps){
    ps.addEventListener('input',()=>{
      progDragging=true;
      const pct=+ps.value;
      ps.style.setProperty('--fill',(pct/10)+'%');
      const posEl=$('plPos'); if(posEl && window.__progDur) posEl.textContent=fmtTime(window.__progDur*pct/1000);
    });
    ps.addEventListener('change',async()=>{
      progDragging=false;
      const pct=+ps.value;
      const pos=Math.round((window.__progDur||0)*pct/1000);
      if(pos<=0) return;
      const r=await api('music','seek',{pos:pos});
      if(r.ok) toast('已跳转到 '+fmtTime(pos),'ok'); else toast(r.msg||'跳转失败','err');
      setTimeout(refreshProgress,600);
    });
  }
  const rq=$('btnRefreshQueue'); if(rq) rq.addEventListener('click',refreshQueue);

  $('btnFallback').addEventListener('click',()=>musicAction('fallback',{q:val('searchKw')||'儿歌'}));
  $('btnPlaylist').addEventListener('click',async()=>{
    const r=await musicAction('playlist',{q:val('loopKw')||'儿歌',loop:cb('loopEnable')?'1':'0'});
    if(r.ok){ currentSongIdx=0; setPlayState(true); }
  });
  $('btnProbe').addEventListener('click',async()=>{
    const r=await api('music','probe'); toast('音源自检完成，详见日志','info');
    if(r.msg) console.log(r.msg);
  });

  // 系统
  $('btnRefreshStatus').addEventListener('click',refreshStatus);
  $('btnGenreStop').addEventListener('click',async()=>{
    const r=await api('music','stop');
    setPlayState(false);
    toast('已停止播放', r.ok?'ok':'err');
    const h=$('genreHint'); if(h) h.textContent='已停止';
  });

  // 对话记录
  const chatPick=(src,btn)=>{
    CHAT_SRC=src;
    ['btnChatAll','btnChatNative','btnChatLLM'].forEach(id=>{
      const b=$(id); if(b) b.classList.toggle('btn-primary', b===btn);
    });
    refreshChat();
  };
  $('btnRefreshChat').addEventListener('click',refreshChat);
  $('btnChatAll').addEventListener('click',e=>chatPick('all',e.currentTarget));
  $('btnChatNative').addEventListener('click',e=>chatPick('native',e.currentTarget));
  $('btnChatLLM').addEventListener('click',e=>chatPick('llm',e.currentTarget));
  $('btnChatRaw').addEventListener('click',showChatRaw);
  $('btnRefreshInfo').addEventListener('click',refreshInfo);
  $('btnCleanCache').addEventListener('click',async()=>{
    if(!confirm('清理缓存？\n\n仅清理运行日志、音乐队列等临时文件与内核页缓存，不会删除配置、备份镜像或分区。')) return;
    const btn=$('btnCleanCache'); btn.disabled=true;
    const r=await api('system','cleancache');
    btn.disabled=false; toast(r.msg||'清理完成',r.ok?'ok':'err');
    if(r.ok) refreshInfo();
  });
  $('btnRestartClient').addEventListener('click',async()=>{
    const r=await api('system','restart'); toast(r.msg||'已重启',r.ok?'ok':'err');
  });
  $('btnReloadLog').addEventListener('click',async()=>{
    const box=$('logBox'); box.style.display='block'; box.textContent='加载中…';
    const r=await api('system','log');
    box.textContent = r.ok
      ? ((r.src?('【来源】'+r.src+'\n\n'):'') + (r.log||'(空)'))
      : ('读取失败：'+r.msg);
  });
  $('btnDownloadCfg').addEventListener('click',async()=>{
    const r=await api('config','get'); if(!r.ok){toast('导出失败','err');return;}
    const blob=new Blob([JSON.stringify(r.cfg,null,2)],{type:'application/json'});
    const a=document.createElement('a'); a.href=URL.createObjectURL(blob);
    a.download='小爱配置备份.json'; a.click(); URL.revokeObjectURL(a.href);
    toast('配置已导出','ok');
  });

  // 分区备份
  $('btnRefreshBackup').addEventListener('click',refreshBackup);
  $('btnDownloadSel').addEventListener('click',downloadSelected);
  const upBtn=$('btnUploadImg'); if(upBtn) upBtn.addEventListener('click',uploadImage);
  const rbBtn=$('btnRescanBad'); if(rbBtn) rbBtn.addEventListener('click',rescanBad);
  $('restoreTarget').addEventListener('change',updateConfirmHint);
  $('btnRestore').addEventListener('click',doRestore);
}

/* ---------- 全局暴露（HTML inline 用） ---------- */
window.doSearch = doSearchWrap;

/* ---------- 启动 ---------- */
async function init(){
  bindEvents();
  setPlayState(false);
  // 只读真实配置；CGI 不可达时明确报错，不用演示数据兜底
  const r = await api('config','get');
  if(r.ok && r.cfg){
    applyConfig(r.cfg);
  }else{
    toast(r.msg || '读取配置失败：请确认已部署到音箱并通过 http://音箱IP:8080/ 访问', 'err');
  }
  refreshStatus();
  refreshInfo();
}
document.addEventListener('DOMContentLoaded',init);
})();
