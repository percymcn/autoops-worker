#!/usr/bin/env bash
set -euo pipefail

# ===========================
# GO ALL IN — PLUS v2 (fixed)
# ===========================
# - Builds services (content engine + worker, trend brief, status)
# - Trend-jacker (Google Trends + RSS) -> POSTs to Content API
# - Scheduler seeds hourly/daily jobs + Boardroom Report
# - Autoposter watches shared /app/out (needs creds later)
# - Telemetry pings /health and alerts
# - Cloudflare: autodetect account, create/reuse tunnel, CNAMEs (multi-domain), systemd
# - DRY_RUN + JSON summary + optional webhook
#
# Required:
#   export CF_API_TOKEN='...'
#   export DOMAINS='fluxeo.net, other.com'   # first is PRIMARY_DOMAIN
#
# Optional (good defaults):
#   export DEFAULT_API_KEY='changeme'
#   export VECTOR_ID='vec_001'
#   export TELEGRAM_BOT_TOKEN=... TELEGRAM_CHAT_ID=...
#   export SLACK_WEBHOOK_URL=...
#   export EXISTING_TUNNEL_ID='abcd1234...'
#   export DRY_RUN=1   # preview only

# ---- Required env ----
: "${CF_API_TOKEN:?Set CF_API_TOKEN}"
: "${DOMAINS:?Set DOMAINS (comma-separated)}"

# ---- Options / defaults ----
EXISTING_TUNNEL_ID="${EXISTING_TUNNEL_ID:-}"
TUNNEL_NAME="${TUNNEL_NAME:-fluxeo-master}"
RUN_SERVICES="${RUN_SERVICES:-1}"
DRY_RUN="${DRY_RUN:-0}"
SUMMARY_PATH="${SUMMARY_PATH:-/tmp/go_all_in_summary.json}"
WEBHOOK_URL="${WEBHOOK_URL:-}"
VECTOR_ID="${VECTOR_ID:-}"
DEFAULT_API_KEY="${DEFAULT_API_KEY:-changeme}"

# feature toggles
TRENDS_ENABLED="${TRENDS_ENABLED:-1}"
SCHEDULER_ENABLED="${SCHEDULER_ENABLED:-1}"
AUTOPOST_ENABLED="${AUTOPOST_ENABLED:-1}"
TELEMETRY_ENABLED="${TELEMETRY_ENABLED:-1}"
BOARDROOM_ENABLED="${BOARDROOM_ENABLED:-1}"

# Notifiers / Ads / Social (drop in later; autoposter idles without these)
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-}"
TW_COOKIES_JSON="${TW_COOKIES_JSON:-}"
TT_COOKIES_JSON="${TT_COOKIES_JSON:-}"
YT_API_KEY="${YT_API_KEY:-}"
META_ACCESS_TOKEN="${META_ACCESS_TOKEN:-}"
GOOGLE_ADS_REFRESH_TOKEN="${GOOGLE_ADS_REFRESH_TOKEN:-}"

# Subdomains we publish per domain
HUB_SUB="${HUB_SUB:-hub}"
TL_SUB="${TL_SUB:-tradelocker}"
TRUE4X_SUB="${TRUE4X_SUB:-true4x}"
CONTENT_SUB="${CONTENT_SUB:-content}"
BRIEF_SUB="${BRIEF_SUB:-brief}"
STATUS_SUB="${STATUS_SUB:-status}"

# Internals
STACK_DIR="${STACK_DIR:-$HOME/millionaire_stack}"
CFG_DIR="${CFG_DIR:-$STACK_DIR/cloudflared}"
NET="${NET:-fluxeo_net}"
TRADER_UI_DIR="${TRADER_UI_DIR:-$HOME/trade-locker-dashboard-cffacb63}"

# Internal service upstreams (cloudflared targets)
HUB_SVC="${HUB_SVC:-http://autoops_hub:8000}"
TL_SVC="${TL_SVC:-http://tradelocker_backend:8000}"
TRUE4X_SVC="${TRUE4X_SVC:-http://true4x_ui:80}"
CONTENT_SVC="${CONTENT_SVC:-http://content_engine_api:8081}"
BRIEF_SVC="${BRIEF_SVC:-http://trend_brief_api:8082}"
STATUS_SVC="${STATUS_SVC:-http://status_site:8083}"

# ---- Helpers ----
say(){ printf "\n\033[1;36m>>> %s\033[0m\n" "$*"; }
warn(){ printf "\033[1;33m[warn]\033[0m %s\n" "$*"; }
api_raw(){ curl -fsSL -H "Authorization: Bearer ${CF_API_TOKEN}" -H "Content-Type: application/json" "$@"; }
do_api(){ if [ "$DRY_RUN" = "1" ]; then echo "[DRY_RUN] curl $*"; else api_raw "$@"; fi }
do_system(){ if [ "$DRY_RUN" = "1" ]; then echo "[DRY_RUN] $*"; else eval "$*"; fi }
need(){ command -v "$1" >/dev/null 2>&1 || (say "Installing $1…" && sudo apt-get update -y && sudo apt-get install -y "$1"); }
emit_summary() {
  jq -nc \
    --arg tunnel_id "${TUNNEL_ID:-}" \
    --arg domains "${DOMAINS}" \
    --arg primary "${PRIMARY_DOMAIN:-}" \
    --arg content "https://${CONTENT_SUB}.${PRIMARY_DOMAIN:-unknown}/health" \
    --arg brief "https://${BRIEF_SUB}.${PRIMARY_DOMAIN:-unknown}/health" \
    --arg status "https://${STATUS_SUB}.${PRIMARY_DOMAIN:-unknown}/" \
    --arg tradelocker "https://${TL_SUB}.${PRIMARY_DOMAIN:-unknown}" \
    '{tunnel_id:$tunnel_id, domains:($domains|split(",")|map(.|gsub("^\\s+|\\s+$";""))),
      primary_domain:$primary, urls:{content:$content, brief:$brief, status:$status, tradelocker:$tradelocker}}' \
    | tee "$SUMMARY_PATH" >/dev/null
  [ -n "$WEBHOOK_URL" ] && curl -fsSL -X POST -H "Content-Type: application/json" -d @"$SUMMARY_PATH" "$WEBHOOK_URL" >/dev/null || true
}

# ---- Pre-reqs ----
need jq
if ! command -v cloudflared >/dev/null 2>&1; then
  say "Installing cloudflared…"
  ARCH="$(uname -m)"; PKG="cloudflared-linux-${ARCH/aarch64/arm64}.deb"
  tmp="$(mktemp)"; curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/${PKG}" -o "$tmp"
  sudo dpkg -i "$tmp" || sudo apt-get -f install -y
  rm -f "$tmp"
fi
docker --version >/dev/null 2>&1 || { echo "Docker required"; exit 1; }
docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET"

mkdir -p "$STACK_DIR"/{cloudflared,content_engine,trend_brief,status,trend_jacker,autoposter,scheduler,telemetry}

# Compute PRIMARY_DOMAIN *early* and export vars so compose can substitute if needed
PRIMARY_DOMAIN="$(echo "$DOMAINS" | awk -F',' '{print $1}' | xargs)"
export PRIMARY_DOMAIN HUB_SUB TL_SUB TRUE4X_SUB CONTENT_SUB BRIEF_SUB STATUS_SUB NET DEFAULT_API_KEY VECTOR_ID TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID SLACK_WEBHOOK_URL

# ---- 1) Services (scaffolds + compose) ----
if [ "$RUN_SERVICES" = "1" ]; then
  say "Writing service scaffolds and docker-compose"

  # Content Engine (API)
  mkdir -p "$STACK_DIR/content_engine/app/{publishers,out}"
  cat > "$STACK_DIR/content_engine/Dockerfile" <<'DOCKER'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app ./app
EXPOSE 8081
CMD ["python","-m","app.run"]
DOCKER
  cat > "$STACK_DIR/content_engine/requirements.txt" <<'REQ'
fastapi==0.111.0
uvicorn==0.30.1
redis==5.0.7
rq==1.16.2
pydantic==2.8.2
python-dateutil==2.9.0.post0
requests==2.32.3
REQ
  cat > "$STACK_DIR/content_engine/app/run.py" <<'PY'
from fastapi import FastAPI
from pydantic import BaseModel
import os, time
from redis import Redis
from rq import Queue
app = FastAPI(title="Content Engine")
REDIS_URL = os.getenv("REDIS_URL","redis://autoops_redis:6379/0")
VECTOR_ID = os.getenv("VECTOR_ID","")
r = Redis.from_url(REDIS_URL, decode_responses=True)
q = Queue("content", connection=r)
class JobIn(BaseModel):
    topic: str = "AI news"
    frequency: str = "daily"
    brand: str | None = None
def generate_content(topic:str)->str:
    ts=int(time.time()); out_dir="/app/out"; os.makedirs(out_dir, exist_ok=True)
    path=f"{out_dir}/{topic.replace(' ','_')}-{ts}.txt"
    open(path,"w").write(f"[{ts}] Script about {topic}\\nHook, body, CTA.\\nVECTOR_ID={VECTOR_ID}\\n")
    return path
def worker_task(payload:dict):
    topic = payload.get("topic","AI news"); path = generate_content(topic)
    return {"ok":True,"path":path}
@app.get("/health")
def health(): return {"ok": True, "service":"content_engine", "vector_id": VECTOR_ID}
@app.post("/enqueue")
def enqueue(job: JobIn):
    j=q.enqueue(worker_task, job.model_dump())
    return {"ok":True, "job_id": j.id}
PY

  # Trend Brief
  mkdir -p "$STACK_DIR/trend_brief/app"
  cat > "$STACK_DIR/trend_brief/Dockerfile" <<'DOCKER'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app ./app
EXPOSE 8082
CMD ["python","-m","app.run"]
DOCKER
  cat > "$STACK_DIR/trend_brief/requirements.txt" <<'REQ'
fastapi==0.111.0
uvicorn==0.30.1
pydantic==2.8.2
sqlmodel==0.0.21
REQ
  cat > "$STACK_DIR/trend_brief/app/run.py" <<'PY'
from fastapi import FastAPI, Depends, HTTPException, Form
from sqlmodel import SQLModel, Field, Session, create_engine, select
from typing import Optional
import os, datetime as dt
DB_URL = "sqlite:///./brief.db"
engine = create_engine(DB_URL, connect_args={"check_same_thread": False})
class Subscriber(SQLModel, table=True):
    id: Optional[int] = Field(default=None, primary_key=True)
    email: str
    created_at: dt.datetime = Field(default_factory=lambda: dt.datetime.utcnow())
class Brief(SQLModel, table=True):
    id: Optional[int] = Field(default=None, primary_key=True)
    date: str
    content: str
def get_sess():
    with Session(engine) as s: yield s
SQLModel.metadata.create_all(engine)
app = FastAPI(title="AI Trend Brief")
ADMIN_KEY = os.getenv("ADMIN_KEY","changeme")
VECTOR_ID = os.getenv("VECTOR_ID","")
@app.get("/health")
def health(): return {"ok": True, "service":"trend_brief", "vector_id": VECTOR_ID}
@app.post("/subscribe")
def subscribe(email: str = Form(...), sess: Session = Depends(get_sess)):
    if "@" not in email: raise HTTPException(400,"invalid email")
    existing = sess.exec(select(Subscriber).where(Subscriber.email==email)).first()
    if existing: return {"ok":True,"message":"already subscribed"}
    s = Subscriber(email=email); sess.add(s); sess.commit()
    return {"ok":True,"message":"subscribed"}
@app.get("/brief/today")
def brief_today(sess: Session = Depends(get_sess)):
    d = dt.date.today().isoformat()
    b = sess.exec(select(Brief).where(Brief.date==d)).first()
    if not b:
        b = Brief(date=d, content=f"Top trends for {d}: AI, LLMs, crypto. VECTOR_ID={VECTOR_ID}")
        sess.add(b); sess.commit()
    return {"date": b.date, "content": b.content}
@app.post("/admin/publish")
def admin_publish(content: str = Form(...), key: str = Form(...), sess: Session = Depends(get_sess)):
    if key != ADMIN_KEY: raise HTTPException(403,"forbidden")
    d = dt.date.today().isoformat()
    b = sess.exec(select(Brief).where(Brief.date==d)).first()
    if b: b.content = content
    else: b = Brief(date=d, content=content); sess.add(b)
    sess.commit(); return {"ok":True,"date": d}
PY

  # Status site
  mkdir -p "$STACK_DIR/status/site"
  cat > "$STACK_DIR/status/Dockerfile" <<'DOCKER'
FROM nginx:alpine
COPY site /usr/share/nginx/html
EXPOSE 8083
CMD ["nginx","-g","daemon off;"]
DOCKER
  cat > "$STACK_DIR/status/site/index.html" <<'HTML'
<!doctype html><html><head><meta charset="utf-8"/><title>Fluxeo Status</title><meta name="viewport" content="width=device-width,initial-scale=1"/><style>
body{font-family:system-ui,-apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif;margin:40px;max-width:900px}
.grid{display:grid;grid-template-columns:1fr 1fr 1fr;gap:12px}.card{border:1px solid #ddd;border-radius:12px;padding:16px}
.ok{color:#0a0}.bad{color:#c00}.small{color:#555;font-size:12px}
</style></head><body><h1>🚦 Fluxeo Status</h1><div class="grid" id="grid"></div>
<script>
const services=[{name:"AutoOps Hub",url:"https://HUB_HOST/health"},{name:"TradeLocker",url:"https://TL_HOST/health"},{name:"True4x UI",url:"https://TRUE4X_HOST/"},{name:"Content Engine",url:"https://CONTENT_HOST/health"},{name:"AI Trend Brief",url:"https://BRIEF_HOST/health"}];
function draw(items){const g=document.getElementById('grid');g.innerHTML="";items.forEach(s=>{const d=document.createElement('div');d.className='card';d.innerHTML=`<div><strong>${s.name}</strong></div><div class="${s.ok?'ok':'bad'}">${s.ok?'OK':'DOWN'}</div><div class="small">${s.ts}</div>`;g.appendChild(d);});}
async function poll(){const now=new Date().toLocaleString();const results=await Promise.all(services.map(async s=>{try{await fetch(s.url,{mode:'no-cors'});return {name:s.name,ok:true,ts:now};}catch(e){return {name:s.name,ok:false,ts:now};}}));draw(results);}poll();setInterval(poll,1e4);
</script></body></html>
HTML

  # Trend-jacker (now POSTs to Content API)
  cat > "$STACK_DIR/trend_jacker/Dockerfile" <<'DOCKER'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app ./app
CMD ["python","-m","app.run"]
DOCKER
  cat > "$STACK_DIR/trend_jacker/requirements.txt" <<'REQ'
pytrends==4.9.2
feedparser==6.0.11
requests==2.32.3
REQ
  mkdir -p "$STACK_DIR/trend_jacker/app"
  cat > "$STACK_DIR/trend_jacker/app/run.py" <<'PY'
import os, time, feedparser, requests
CONTENT_API=os.getenv("CONTENT_API","http://content_engine_api:8081/enqueue")
REGION=os.getenv("REGION","US")
INTERVAL=int(os.getenv("INTERVAL_SEC","3600"))
def trends():
    try:
        from pytrends.request import TrendReq
        pt=TrendReq(hl='en-US', tz=360); pt.build_payload(kw_list=['AI','crypto','stocks'], timeframe='now 1-d', geo=REGION)
        rel=pt.related_queries()
        kws=set()
        for _,v in rel.items():
            if v and 'top' in v and v['top'] is not None:
                for _,row in v['top'].iterrows(): kws.add(row['query'])
        return list(kws)[:20]
    except Exception:
        return ['AI news','crypto news','stock market news']
def rss():
    urls=["https://news.ycombinator.com/rss","https://www.theverge.com/rss/index.xml"]
    topics=set()
    for u in urls:
        try:
            d=feedparser.parse(u)
            for e in d.entries[:10]:
                topics.add(e.title.split(':')[0][:80])
        except: pass
    return list(topics)
def enqueue(topic):
    try:
        requests.post(CONTENT_API, json={"topic": topic, "frequency":"adhoc"}, timeout=5)
    except: pass
def loop():
    while True:
        for t in (trends()+rss())[:30]:
            enqueue(t)
        time.sleep(INTERVAL)
if __name__=="__main__":
    loop()
PY

  # Autoposter (scaffold; needs creds later)
  cat > "$STACK_DIR/autoposter/Dockerfile" <<'DOCKER'
FROM mcr.microsoft.com/playwright/python:v1.46.0-jammy
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app ./app
CMD ["python","-m","app.run"]
DOCKER
  cat > "$STACK_DIR/autoposter/requirements.txt" <<'REQ'
requests==2.32.3
pydantic==2.8.2
python-dateutil==2.9.0.post0
REQ
  mkdir -p "$STACK_DIR/autoposter/app/out"
  cat > "$STACK_DIR/autoposter/app/run.py" <<'PY'
import os, time, glob
from datetime import datetime
OUT_DIR=os.getenv("OUT_DIR","/app/out")
PLATFORMS=os.getenv("PLATFORMS","tiktok,youtube,instagram").split(",")
def has_creds():
    return bool(os.getenv("TT_COOKIES_JSON") or os.getenv("YT_API_KEY"))
def loop():
    os.makedirs(OUT_DIR, exist_ok=True)
    print("Autoposter watching", OUT_DIR, "platforms:", PLATFORMS)
    while True:
        for p in sorted(glob.glob(f"{OUT_DIR}/*"))[:10]:
            print(datetime.utcnow().isoformat(),"FOUND",p)
            if not has_creds():
                print("No social creds yet -> dry-run only.")
            # TODO: per-platform upload once creds are provided
        time.sleep(30)
if __name__=="__main__":
    loop()
PY

  # Scheduler (seeds jobs + Boardroom to Telegram/Slack)
  cat > "$STACK_DIR/scheduler/Dockerfile" <<'DOCKER'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app ./app
CMD ["python","-m","app.run"]
DOCKER
  cat > "$STACK_DIR/scheduler/requirements.txt" <<'REQ'
requests==2.32.3
pydantic==2.8.2
REQ
  mkdir -p "$STACK_DIR/scheduler/app"
  cat > "$STACK_DIR/scheduler/app/run.py" <<'PY'
import os, time, requests, datetime as dt
CONTENT_API=os.getenv("CONTENT_API","http://content_engine_api:8081/enqueue")
TELEGRAM_BOT=os.getenv("TELEGRAM_BOT_TOKEN","")
TELEGRAM_CHAT=os.getenv("TELEGRAM_CHAT_ID","")
SLACK_URL=os.getenv("SLACK_WEBHOOK_URL","")
PRIMARY=os.getenv("PRIMARY_DOMAIN","")
content_url=f"https://content.{PRIMARY}/health" if PRIMARY else ""
brief_url=f"https://brief.{PRIMARY}/health" if PRIMARY else ""
status_url=f"https://status.{PRIMARY}/" if PRIMARY else ""
def notify(msg):
    if TELEGRAM_BOT and TELEGRAM_CHAT:
        try:
            requests.post(f"https://api.telegram.org/bot{TELEGRAM_BOT}/sendMessage",
                          data={"chat_id":TELEGRAM_CHAT,"text":msg})
        except: pass
    if SLACK_URL:
        try: requests.post(SLACK_URL, json={"text":msg})
        except: pass
def boardroom_report():
    today=dt.date.today().isoformat()
    ok=0
    for u in filter(None,[content_url, brief_url, status_url]):
        try: requests.get(u, timeout=5); ok+=1
        except: pass
    notify(f"Boardroom {today}: OK={ok}/3")
def enqueue(topic:str):
    try: requests.post(CONTENT_API, json={"topic": topic, "frequency":"adhoc"}, timeout=5)
    except: pass
def loop():
    last_daily=None; last_hour=None
    while True:
        now=dt.datetime.utcnow()
        if (not last_hour) or (now-last_hour).seconds>3600:
            enqueue("top trends"); last_hour=now
        if (not last_daily) or (now.date()!=last_daily.date() and now.hour>=9):
            enqueue("AI news daily recap"); boardroom_report(); last_daily=now
        time.sleep(30)
if __name__=="__main__":
    loop()
PY

  # Telemetry (health alerts)
  cat > "$STACK_DIR/telemetry/Dockerfile" <<'DOCKER'
FROM python:3.11-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app ./app
CMD ["python","-m","app.run"]
DOCKER
  cat > "$STACK_DIR/telemetry/requirements.txt" <<'REQ'
requests==2.32.3
REQ
  mkdir -p "$STACK_DIR/telemetry/app"
  cat > "$STACK_DIR/telemetry/app/run.py" <<'PY'
import os, time, requests
TELEGRAM_BOT=os.getenv("TELEGRAM_BOT_TOKEN","")
TELEGRAM_CHAT=os.getenv("TELEGRAM_CHAT_ID","")
SLACK_URL=os.getenv("SLACK_WEBHOOK_URL","")
TARGETS=[t.strip() for t in os.getenv("TARGETS","").split(",") if t.strip()]
def notify(msg):
    if TELEGRAM_BOT and TELEGRAM_CHAT:
        try:
            requests.post(f"https://api.telegram.org/bot{TELEGRAM_BOT}/sendMessage",
                          data={"chat_id":TELEGRAM_CHAT,"text":msg})
        except: pass
    if SLACK_URL:
        try: requests.post(SLACK_URL, json={"text":msg})
        except: pass
def loop():
    while True:
        down=[]
        for t in TARGETS:
            try:
                r=requests.get(t, timeout=5); 
                if r.status_code>=400: down.append(t)
            except: down.append(t)
        if down:
            notify("⚠️ Telemetry DOWN: " + ", ".join(down))
        time.sleep(60)
if __name__=="__main__":
    loop()
PY

  # Compose (note: variables are expanded NOW because heredoc is unquoted)
  cat > "$STACK_DIR/docker-compose.yml" <<YML
services:
  content_engine_api:
    build: ./content_engine
    image: content_engine:latest
    container_name: content_engine_api
    environment:
      - REDIS_URL=redis://autoops_redis:6379/0
      - VECTOR_ID=${VECTOR_ID}
    networks: [${NET}]
    restart: unless-stopped
    volumes: [autopost_out:/app/out]

  # RQ worker to process the queued content jobs
  content_engine_worker:
    image: content_engine:latest
    container_name: content_engine_worker
    environment:
      - REDIS_URL=redis://autoops_redis:6379/0
      - VECTOR_ID=${VECTOR_ID}
    command: ["rq","worker","-u","redis://autoops_redis:6379/0","content"]
    networks: [${NET}]
    restart: unless-stopped
    depends_on: [content_engine_api]
    volumes: [autopost_out:/app/out]

  trend_brief_api:
    build: ./trend_brief
    image: trend_brief:latest
    container_name: trend_brief_api
    environment:
      - ADMIN_KEY=${DEFAULT_API_KEY}
      - VECTOR_ID=${VECTOR_ID}
    networks: [${NET}]
    restart: unless-stopped
    volumes: [brief_data:/app]

  status_site:
    build: ./status
    image: status_site:latest
    container_name: status_site
    networks: [${NET}]
    restart: unless-stopped
    ports: ["8083:80"]

  trend_jacker:
    build: ./trend_jacker
    image: trend_jacker:latest
    container_name: trend_jacker
    environment:
      - CONTENT_API=http://content_engine_api:8081/enqueue
      - REGION=US
      - INTERVAL_SEC=3600
    networks: [${NET}]
    restart: unless-stopped
    depends_on: [content_engine_api]

  autoposter:
    build: ./autoposter
    image: autoposter:latest
    container_name: autoposter
    environment:
      - OUT_DIR=/app/out
      - TT_COOKIES_JSON=${TT_COOKIES_JSON}
      - YT_API_KEY=${YT_API_KEY}
      - TW_COOKIES_JSON=${TW_COOKIES_JSON}
    networks: [${NET}]
    restart: unless-stopped
    volumes: [autopost_out:/app/out]

  scheduler:
    build: ./scheduler
    image: scheduler:latest
    container_name: scheduler
    environment:
      - CONTENT_API=http://content_engine_api:8081/enqueue
      - TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN}
      - TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID}
      - SLACK_WEBHOOK_URL=${SLACK_WEBHOOK_URL}
      - PRIMARY_DOMAIN=${PRIMARY_DOMAIN}
    networks: [${NET}]
    restart: unless-stopped
    depends_on: [content_engine_api, trend_brief_api]

  telemetry:
    build: ./telemetry
    image: telemetry:latest
    container_name: telemetry
    environment:
      - TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN}
      - TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID}
      - SLACK_WEBHOOK_URL=${SLACK_WEBHOOK_URL}
      - TARGETS=https://${CONTENT_SUB}.${PRIMARY_DOMAIN}/health,https://${BRIEF_SUB}.${PRIMARY_DOMAIN}/health,https://${STATUS_SUB}.${PRIMARY_DOMAIN}/
    networks: [${NET}]
    restart: unless-stopped

networks: { ${NET}: { external: true } }
volumes: { brief_data: {}, autopost_out: {} }
YML

  say "Building & starting services"
  do_system "docker compose -f '$STACK_DIR/docker-compose.yml' build"
  do_system "docker compose -f '$STACK_DIR/docker-compose.yml' up -d"

  # TradeLocker UI env patch (if present)
  TL_ORIGIN="https://${TL_SUB}.${PRIMARY_DOMAIN}"
  if [ -d "$TRADER_UI_DIR" ]; then
    say "Patching TradeLocker UI → ${TL_ORIGIN}"
    cd "$TRADER_UI_DIR"
    touch .env
    grep -q '^VITE_API_ORIGIN=' .env && sed -i.bak "s#^VITE_API_ORIGIN=.*#VITE_API_ORIGIN=${TL_ORIGIN}#" .env || echo "VITE_API_ORIGIN=${TL_ORIGIN}" >> .env
    grep -q '^VITE_DEFAULT_API_KEY=' .env && sed -i.bak "s#^VITE_DEFAULT_API_KEY=.*#VITE_DEFAULT_API_KEY=${DEFAULT_API_KEY}#" .env || echo "VITE_DEFAULT_API_KEY=${DEFAULT_API_KEY}" >> .env
    if [ -f Dockerfile ]; then
      do_system "docker build -t tradelocker_ui:clean ."
      do_system "docker rm -f true4x_ui >/dev/null 2>&1 || true"
      do_system "docker run -d --name true4x_ui --network '$NET' -p 5097:80 tradelocker_ui:clean"
    fi
  fi
else
  warn "RUN_SERVICES=0 — skipping service build/start"
fi

# ---- 2) Cloudflare: account, tunnel, DNS, systemd ----
say "Cloudflare: verify token & account"
VERIFY="$(curl -fsSL -H "Authorization: Bearer ${CF_API_TOKEN}" https://api.cloudflare.com/client/v4/user/tokens/verify)"
ACCOUNT_ID="$(echo "$VERIFY" | jq -r '.result?.account?.id // empty')"
if [ -z "$ACCOUNT_ID" ] || [ "$ACCOUNT_ID" = "null" ]; then
  ACCS="$(do_api https://api.cloudflare.com/client/v4/accounts)"
  ACCOUNT_ID="$(echo "$ACCS" | jq -r '.result[0].id // empty')"
fi
[ -n "$ACCOUNT_ID" ] || { echo "Could not determine ACCOUNT_ID"; exit 1; }
say "ACCOUNT_ID=$ACCOUNT_ID"

if [ -n "$EXISTING_TUNNEL_ID" ]; then
  TUNNEL_ID="$EXISTING_TUNNEL_ID"
  say "Using EXISTING_TUNNEL_ID=$TUNNEL_ID"
else
  say "Find or create tunnel '${TUNNEL_NAME}'"
  LIST="$(do_api "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/cfd_tunnel?name=${TUNNEL_NAME}")"
  TUNNEL_ID="$(echo "$LIST" | jq -r '.result[0].id // empty')"
  if [ -z "$TUNNEL_ID" ]; then
    SECRET="$(head -c 32 /dev/urandom | base64)"
    CREATE="$(do_api -X POST "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/cfd_tunnel" \
      --data "$(jq -nc --arg name "$TUNNEL_NAME" --arg secret "$SECRET" '{name:$name,config_src:"cloudflare",tunnel_secret:$secret}')" )"
    TUNNEL_ID="$(echo "$CREATE" | jq -r '.result.id')"
  fi
fi
[ -n "$TUNNEL_ID" ] || { echo "No TUNNEL_ID"; exit 1; }

say "Request token for tunnel run"
TOKEN="$(do_api -X POST "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/token" | jq -r '.result.token')"
[ -n "$TOKEN" ] && [ "$TOKEN" != "null" ] || { echo "No tunnel token"; exit 1; }

mkdir -p "$CFG_DIR"
cat > "$CFG_DIR/config.yml" <<YML
tunnel: ${TUNNEL_ID}
credentials-file: ""
ingress:
  - hostname: ${HUB_SUB}.${PRIMARY_DOMAIN}
    service: ${HUB_SVC}
  - hostname: ${TL_SUB}.${PRIMARY_DOMAIN}
    service: ${TL_SVC}
  - hostname: ${TRUE4X_SUB}.${PRIMARY_DOMAIN}
    service: ${TRUE4X_SVC}
  - hostname: ${CONTENT_SUB}.${PRIMARY_DOMAIN}
    service: ${CONTENT_SVC}
  - hostname: ${BRIEF_SUB}.${PRIMARY_DOMAIN}
    service: ${BRIEF_SVC}
  - hostname: ${STATUS_SUB}.${PRIMARY_DOMAIN}
    service: ${STATUS_SVC}
  - service: http_status:404
YML

say "Upserting six CNAMEs per domain"
TARGET="${TUNNEL_ID}.cfargotunnel.com"
IFS=',' read -r -a DOM_ARR <<< "$DOMAINS"
for DOMAIN in "${DOM_ARR[@]}"; do
  DOMAIN="$(echo "$DOMAIN" | xargs)"; [ -n "$DOMAIN" ] || continue
  ZR="$(do_api "https://api.cloudflare.com/client/v4/zones?name=${DOMAIN}")"
  ZONE_ID="$(echo "$ZR" | jq -r '.result[0].id // empty')"
  if [ -z "$ZONE_ID" ]; then warn "No zone for ${DOMAIN}"; continue; fi
  upsert(){
    local fqdn="$1.${DOMAIN}"
    local rid; rid="$(do_api "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records?type=CNAME&name=${fqdn}" | jq -r '.result[0].id // empty')"
    local data; data="$(jq -nc --arg name "$fqdn" --arg target "$TARGET" '{type:"CNAME",name:$name,content:$target,proxied:true,ttl:1}')"
    if [ -n "$rid" ]; then do_api -X PUT "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${rid}" --data "$data" >/dev/null
    else do_api -X POST "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records" --data "$data" >/dev/null; fi
    echo "  CNAME ok: ${fqdn} → ${TARGET}"
  }
  upsert "$HUB_SUB"; upsert "$TL_SUB"; upsert "$TRUE4X_SUB"; upsert "$CONTENT_SUB"; upsert "$BRIEF_SUB"; upsert "$STATUS_SUB"
done

# systemd for cloudflared
say "Installing systemd unit cloudflared-${TUNNEL_ID}.service"
UNIT="/etc/systemd/system/cloudflared-${TUNNEL_ID}.service"
if [ "$DRY_RUN" = "1" ]; then
  echo "[DRY_RUN] write $UNIT + enable/start"
else
  sudo bash -c "cat > '$UNIT'" <<UNIT
[Unit]
Description=Cloudflared Tunnel (${TUNNEL_ID})
After=network-online.target
Wants=network-online.target
[Service]
Environment=TOKEN=${TOKEN}
Environment=CONFIG=${CFG_DIR}/config.yml
ExecStart=/usr/local/bin/cloudflared --no-autoupdate --config \${CONFIG} tunnel run --token \${TOKEN}
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT
  sudo systemctl daemon-reload
  sudo systemctl enable "cloudflared-${TUNNEL_ID}.service"
  sudo systemctl restart "cloudflared-${TUNNEL_ID}.service"
fi

# Replace status placeholders with the primary domain (for clickable links)
sed -i "s#HUB_HOST#${HUB_SUB}.${PRIMARY_DOMAIN}#g"         "$STACK_DIR/status/site/index.html" || true
sed -i "s#TL_HOST#${TL_SUB}.${PRIMARY_DOMAIN}#g"           "$STACK_DIR/status/site/index.html" || true
sed -i "s#TRUE4X_HOST#${TRUE4X_SUB}.${PRIMARY_DOMAIN}#g"   "$STACK_DIR/status/site/index.html" || true
sed -i "s#CONTENT_HOST#${CONTENT_SUB}.${PRIMARY_DOMAIN}#g" "$STACK_DIR/status/site/index.html" || true
sed -i "s#BRIEF_HOST#${BRIEF_SUB}.${PRIMARY_DOMAIN}#g"     "$STACK_DIR/status/site/index.html" || true

# summary + (optional) webhook ping
emit_summary

say "DONE ✅"
echo "TUNNEL_ID=${TUNNEL_ID}"
echo "PRIMARY_DOMAIN=${PRIMARY_DOMAIN}"
echo "Summary: ${SUMMARY_PATH}"
