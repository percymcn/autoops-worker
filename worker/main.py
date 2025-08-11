import os, json, pathlib, subprocess, shlex, hashlib, re
from typing import Dict, Any
import redis
import urllib.request, urllib.parse, ssl
from patch import propose_fix  # our helper

REDIS_URL   = os.environ.get("REDIS_URL", "redis://autoops_redis:6379/0")
JOBS_QUEUE = os.getenv("QUEUE", "jobs:big")
RESULTS_PREF= "results:"
LEARN_PREF  = "learn:"
MAX_TRIES   = int(os.environ.get("MAX_TRIES", "10"))
CMD_TIMEOUT = int(os.environ.get("CMD_TIMEOUT_SEC", "1800"))

r = redis.Redis.from_url(REDIS_URL)

def _notify(payload):
    msg = payload.copy()
    # make short
    jid = msg.get("id","?")
    ok  = msg.get("ok")
    err = msg.get("error","")
    phases = msg.get("phases",{})
    tail = ""
    # get a short stderr tail if failed
    if not ok:
        for ph in ("build","test","deploy"):
            phv = phases.get(ph)
            if phv and not phv.get("ok"):
                atts = phv.get("attempts",[])
                if atts:
                    tail = (atts[-1].get("stderr","") or atts[-1].get("stdout",""))[-280:]
                break
    text = f"[AutoOps] job {jid}: {'OK' if ok else 'FAILED'}"
    if err: text += f" ({err})"
    if tail: text += f"\n---\n{tail}"

    # Slack
    hook = os.environ.get("SLACK_WEBHOOK_URL","").strip()
    if hook:
        try:
            data = json.dumps({"text": text}).encode("utf-8")
            req = urllib.request.Request(hook, data=data, headers={"Content-Type":"application/json"})
            urllib.request.urlopen(req, context=ssl.create_default_context(), timeout=10).read()
        except Exception as e:
            pass

    # Telegram
    tok = os.environ.get("TELEGRAM_BOT_TOKEN","").strip()
    chat= os.environ.get("TELEGRAM_CHAT_ID","").strip()
    if tok and chat:
        try:
            url = f"https://api.telegram.org/bot{tok}/sendMessage"
            data = urllib.parse.urlencode({"chat_id": chat, "text": text}).encode("utf-8")
            urllib.request.urlopen(urllib.request.Request(url, data=data), timeout=10).read()
        except Exception as e:
            pass


_BAD_PATTERNS = [
    r"(^|\s)rm\s+-rf\s+\/(\s|$)",
    r":\(\)\s*{\s*:\s*\|\s*:\s*;\s*}\s*;.*",
    r"\bshutdown\b|\breboot\b|\bhalt\b",
    r"\bdocker\s+system\s+prune\b.*\b-a\b.*\b-f\b",
]

def is_safe(cmd: str) -> bool:
    c = (cmd or "").strip()
    if not c: return False
    return not any(re.search(p, c) for p in _BAD_PATTERNS)

def run(cmd: str, cwd: str, env: Dict[str,str] | None = None, timeout: int = CMD_TIMEOUT) -> Dict[str, Any]:
    e = os.environ.copy()
    if env: e.update({str(k): str(v) for k,v in env.items()})
    p = subprocess.run(cmd, shell=True, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=e)
    return {"cmd": cmd, "rc": p.returncode, "stdout": p.stdout[-8000:], "stderr": p.stderr[-8000:]}

def norm_sig(stderr: str) -> str:
    s = (stderr or "").strip()
    if not s: return "empty"
    return hashlib.sha1(s[:240].encode("utf-8", errors="ignore")).hexdigest()

def ensure_repo(repo: str, branch: str, repo_dir: str) -> Dict[str, Any]:
    import urllib.parse
    pathlib.Path(repo_dir).mkdir(parents=True, exist_ok=True)

    # Inject GitHub token into HTTPS URL to avoid prompts/rate limits
    gh = os.environ.get("GITHUB_TOKEN")
    repo_url = repo
    if gh and repo.startswith("https://github.com/") and "@github.com" not in repo:
        # https://<token>@github.com/owner/repo[.git]
        tail = repo[len("https://github.com/"):]
        repo_url = "https://" + urllib.parse.quote(gh, safe="") + "@github.com/" + tail

    if not (pathlib.Path(repo_dir) / ".git").exists():
        clone = run(f"git clone {shlex.quote(repo_url)} .", repo_dir)
        if clone["rc"] != 0:
            return {"ok": False, "step": "clone", **clone}

    fetch    = run("git fetch --all --prune", repo_dir)
    checkout = run(f"git checkout -f {shlex.quote(branch)} || git checkout -b {shlex.quote(branch)} origin/{shlex.quote(branch)} || true", repo_dir)
    pull     = run("git reset --hard && git pull --rebase || true", repo_dir)
    ok = (fetch["rc"] == 0 and pull["rc"] == 0)
    return {"ok": ok, "fetch": fetch, "checkout": checkout, "pull": pull}


def push_result(job_id: str, payload: Dict[str, Any]):
    r.rpush(f"{RESULTS_PREF}{job_id}", json.dumps(payload))

def try_phase(repo: str, phase: str, base_cmd: str, workdir: str, env: Dict[str,str]) -> Dict[str, Any]:
    attempts: list[dict] = []
    if not base_cmd:
        return {"ok": True, "attempts": attempts}
    candidate = base_cmd
    last_err = ""
    for i in range(1, MAX_TRIES + 1):
        if not is_safe(candidate):
            attempts.append({"n": i, "cmd": candidate, "rc": -1, "stdout": "", "stderr": "rejected_unsafe_command"})
            return {"ok": False, "attempts": attempts, "error": "unsafe_command"}
        res = run(candidate, workdir, env)
        rec = {k: (v if k not in ("stdout","stderr") else v[-2000:]) for k,v in res.items()}
        rec["n"] = i
        attempts.append(rec)
        if res["rc"] == 0:
            if i > 1:
                r.set(f"{LEARN_PREF}{repo}:{phase}:{norm_sig(last_err)}", candidate)
            return {"ok": True, "attempts": attempts}
        last_err = res.get("stderr","") or res.get("stdout","") or ""
        fix, note = propose_fix(repo, phase, workdir, candidate, res.get("stdout",""), res.get("stderr",""), attempts, r=r, LEARN_PREF=LEARN_PREF)
        attempts[-1]["ai_note"] = note
        attempts[-1]["ai_suggestion"] = fix or ""
        if fix and fix.strip() != candidate.strip():
            candidate = fix
            continue
        # else: retry same candidate; GPT/heuristic may improve on next loop
    return {"ok": False, "attempts": attempts, "error": "max_tries_exceeded"}

def process(job: Dict[str, Any]):
    job_id = job["id"]; repo = job["repo"]
    branch = job.get("branch", "main")
    env    = job.get("env") or {}
    workdir= f"/workdir/{job_id}"
    build_cmd = job.get("build", ""); test_cmd = job.get("test", ""); deploy_cmd = job.get("deploy", "")

    result: Dict[str, Any] = {"id": job_id, "ok": False, "repo": {}, "phases": {}}

    repo_res = ensure_repo(repo, branch, workdir)
    result["repo"] = repo_res
    if not repo_res.get("ok"):
        result["error"] = "git_sync_failed"; push_result(job_id, result); return

    for phase, cmd in (("build", build_cmd), ("test", test_cmd), ("deploy", deploy_cmd)):
        if not cmd:
            result["phases"][phase] = {"ok": True, "attempts": []}
            continue
        out = try_phase(repo, phase, cmd, workdir, env)
        result["phases"][phase] = out
        if not out.get("ok"):
            result["ok"] = False; result["error"] = f"{phase}_failed"; push_result(job_id, result); return

    result["ok"] = True
    push_result(job_id, result)

def main_loop():
    print("[worker] starting; queue:", JOBS_QUEUE, "redis:", REDIS_URL, "max_tries:", MAX_TRIES, flush=True)
    while True:
        task = r.brpop(JOBS_QUEUE, timeout=5)
        if not task: continue
        try:
            job = json.loads(task[1])
            if not isinstance(job, dict) or "id" not in job or "repo" not in job:
                push_result("unknown", {"ok": False, "error": f"bad job payload: {job!r}"}); continue
            process(job)
        except Exception as e:
            try: jid = job.get("id","unknown")
            except: jid = "unknown"
            push_result(jid, {"ok": False, "error": f"worker exception: {e}"})
if __name__ == "__main__":
    main_loop()
