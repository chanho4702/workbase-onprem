#!/usr/bin/env python3
"""render-matrix.sh가 부르는 단언 — `docker compose config --format json` 모델을 검사한다(리포 유지용).

인수: model.json services.txt products search mail obs docs tls derived.env versions.lock secrets.env workbase.env
"""
import json
import os
import sys

model_path, services_path, products, search, mail, obs, docs, tls, derived_path, lock_path, secrets_path, config_path = sys.argv[1:13]
model = json.load(open(model_path, encoding="utf-8"))
services = model.get("services", {})
active = set(open(services_path, encoding="utf-8").read().split())
derived = dict(
    line.rstrip("\n").split("=", 1)
    for line in open(derived_path, encoding="utf-8")
    if "=" in line and not line.startswith("#")
)
def read_env(path):
    out = {}
    for line in open(path, encoding="utf-8"):
        line = line.rstrip("\n")
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            out[k] = v
    return out

secrets = read_env(secrets_path)
config = read_env(config_path)
errors = []

def err(msg):
    errors.append(msg)

# 1) 활성 서비스 집합 = 코어 + 제품 + 옵션
core = {"postgres", "db-init", "valkey", "minio", "minio-init", "keycloak", "eureka", "gateway", "auth-server", "org-service", "web"}
expected = set(core)
plist = [p for p in products.split(",") if p]
if "wiki" in plist:
    expected |= {"wiki-backend", "collaboration-service"}
if "alm" in plist:
    expected.add("alm-backend")
if "board" in plist:
    expected.add("board-service")
if "agent" in plist:
    expected.add("agent-service")
if search == "opensearch":
    expected |= {"search-service", "opensearch"}
elif search == "external":
    expected.add("search-service")
if mail == "relay":
    expected.add("mail-relay")
elif mail == "full":
    expected.add("mail")
if obs == "on":
    expected |= {"loki", "prometheus", "alloy", "grafana"}
if docs == "on":
    expected.add("docs-backend")
if active != expected:
    err(f"활성 서비스 불일치: 빠짐={sorted(expected - active)} 남음={sorted(active - expected)}")

# 2) 호스트 게시 포트 — web 80/443(TLS 비종단 모드면 443은 루프백), mail full만 메일 포트
allowed = {"80", "443"} | ({"25", "465", "587", "993"} if mail == "full" else set())
for name in active:
    for p in services.get(name, {}).get("ports", []) or []:
        published = str(p.get("published", ""))
        host_ip = p.get("host_ip", "")
        if name == "web":
            want_ports = {config.get("HTTP_PORT", "80"), config.get("HTTPS_PORT", "443")}
            if published not in want_ports:
                err(f"web 게시 포트 {published}가 설정 HTTP_PORT/HTTPS_PORT({sorted(want_ports)})와 다름")
            if published == config.get("HTTPS_PORT", "443") and tls in ("off", "external") and host_ip != "127.0.0.1":
                err(f"TLS_MODE={tls}인데 443이 루프백이 아닌 곳에 게시됨({host_ip or '0.0.0.0'})")
            continue
        if name == "mail" and published in allowed:
            continue
        err(f"{name}: 허용 밖 호스트 포트 게시 {host_ip}:{published}")

# 3) 이미지 — lock에 있는 ref만, latest·리터럴 없음
lock_refs = set()
for line in open(lock_path, encoding="utf-8"):
    cols = line.split()
    if len(cols) == 6 and not line.startswith("#") and cols[1] in ("pull", "build"):
        lock_refs.add(f"{cols[2]}:{cols[3]}")
for name in active:
    image = services[name].get("image", "")
    if image not in lock_refs:
        err(f"{name}: lock 밖 이미지 {image}")
    if image.endswith(":latest"):
        err(f"{name}: latest 태그")

# 4) 상시 서비스 — restart·mem_limit·healthcheck·pull_policy
for name in active:
    s = services[name]
    if s.get("pull_policy") != "never":
        err(f"{name}: pull_policy가 never가 아님({s.get('pull_policy')})")
    if s.get("restart") == "unless-stopped":
        if not s.get("mem_limit"):
            err(f"{name}: mem_limit 없음")
        if not s.get("healthcheck") or s["healthcheck"].get("disable"):
            err(f"{name}: healthcheck 없음")
    elif name not in ("db-init", "minio-init"):
        err(f"{name}: restart 정책이 unless-stopped가 아님({s.get('restart')})")

# 5) service_healthy 대상은 healthcheck 보유
for name in active:
    for dep, cond in (services[name].get("depends_on") or {}).items():
        if cond.get("condition") == "service_healthy" and dep in active:
            if not services[dep].get("healthcheck"):
                err(f"{name} → {dep}: service_healthy 대상에 healthcheck 없음")
        if dep not in active and cond.get("required", True):
            err(f"{name} → {dep}: 필수 의존 서비스가 활성 집합에 없음")

# 6) 바인드 소스 — 릴리스 디렉터리·TLS 디렉터리·렌더된 realm·도커 소켓만(운영 머신 고유 경로 금지)
wb_home = os.path.realpath(os.environ.get("WB_HOME", "."))
allowed_binds = {derived.get("WB_TLS_DIR", ""), derived.get("WB_REALM_FILE", ""), "/var/run/docker.sock"}
def norm(p):
    return os.path.realpath(p).replace("\\", "/").lower()
for name in active:
    for v in services[name].get("volumes", []) or []:
        if v.get("type") != "bind":
            continue
        src = v.get("source", "")
        if src in allowed_binds or norm(src).startswith(norm(wb_home)):
            continue
        err(f"{name}: 허용 밖 바인드 소스 {src}")

# 7) SEARCH_SERVICE_URI는 어디에도 없다(스위치 무력화 금지)
for name in active:
    if "SEARCH_SERVICE_URI" in (services[name].get("environment") or {}):
        err(f"{name}: SEARCH_SERVICE_URI가 들어 있음")

# 8) 파생값 — 게이트웨이 PLATFORM_PRODUCTS·web WB_PRODUCTS = 스위치
gw = services["gateway"]["environment"]
if gw.get("PLATFORM_PRODUCTS") != products:
    err(f"gateway PLATFORM_PRODUCTS={gw.get('PLATFORM_PRODUCTS')} ≠ {products}")
if services["web"]["environment"].get("WB_PRODUCTS") != products:
    err("web WB_PRODUCTS 불일치")
expected_proxy = derived["WB_WEB_IP"].replace(".", "\\.")
if gw.get("GATEWAY_TRUSTED_PROXIES") != expected_proxy:
    err(f"gateway GATEWAY_TRUSTED_PROXIES={gw.get('GATEWAY_TRUSTED_PROXIES')} ≠ {expected_proxy}")
web_ip = services["web"]["networks"]["default"].get("ipv4_address")
if web_ip != derived["WB_WEB_IP"]:
    err(f"web 고정 IP {web_ip} ≠ {derived['WB_WEB_IP']}")
auth = services["auth-server"]["environment"]
public = derived["PLATFORM_PUBLIC_URL"]
if not auth["KEYCLOAK_FRONT_ISSUER"].startswith(public + "/auth/realms/"):
    err("auth KEYCLOAK_FRONT_ISSUER가 공개 URL/auth/realms/에서 파생되지 않음")
if not auth["KEYCLOAK_ISSUER_URI"].startswith("http://keycloak:8080/auth/realms/"):
    err("auth KEYCLOAK_ISSUER_URI가 내부 주소가 아님(split-horizon)")
if auth["COOKIE_SECURE"] != ("false" if tls == "off" else "true"):
    err(f"COOKIE_SECURE={auth['COOKIE_SECURE']} (tls={tls})")
if tls in ("provided", "selfsigned", "external") and not public.startswith("https://"):
    err(f"TLS_MODE={tls}인데 공개 URL이 https가 아님: {public}")

# 9) 위키 레플리카는 compose 안에서 고정
if "wiki-backend" in active and "replicas" not in (services["wiki-backend"].get("deploy") or {}):
    err("wiki-backend deploy.replicas 없음")

# 10) mem_limit 기본값 = 사전 점검 메모리 표(lib/preflight.sh WB_MEM_DEFAULT) — 어긋나면 점검이 틀린 합을 낸다
import re
pf = open(os.path.join(os.environ.get("WB_HOME", "."), "lib", "preflight.sh"), encoding="utf-8").read()
m = re.search(r"WB_MEM_DEFAULT=\((.*?)\)", pf, re.S)
table = dict(re.findall(r"\[(\w+)\]=(\d+)", m.group(1))) if m else {}
svc_key = {"postgres": "postgres", "keycloak": "keycloak", "valkey": "valkey", "minio": "minio", "eureka": "eureka",
           "gateway": "gateway", "auth-server": "auth", "org-service": "org", "web": "web", "wiki-backend": "wiki",
           "collaboration-service": "collab", "alm-backend": "alm", "board-service": "board", "agent-service": "agent",
           "docs-backend": "docs"}
for name, key in svc_key.items():
    if name not in active:
        continue
    want = int(table.get(key, -1)) * 1024 * 1024
    got = int(services[name].get("mem_limit") or 0)
    if want != got:
        err(f"{name}: mem_limit {got} ≠ 사전 점검 표 {key}={table.get(key)}MiB")

# 11) 서비스 간 gRPC 토큰·모드 — 렌더 결과가 비밀값 파일·설정과 같다(호출 셸 환경이 덮지 못함, P1-01)
tok = secrets.get("PLATFORM_GRPC_TOKEN", "")
if len(tok.strip()) < 32:
    err("secrets.env PLATFORM_GRPC_TOKEN이 비었거나 짧음")
seen_token = 0
for name in active:
    env = services[name].get("environment") or {}
    if "PLATFORM_GRPC_TOKEN" in env:
        seen_token += 1
        if env["PLATFORM_GRPC_TOKEN"] != tok:
            err(f"{name}: PLATFORM_GRPC_TOKEN이 secrets.env 값과 다름")
    if "PLATFORM_GRPC_AUTH_MODE" in env and env["PLATFORM_GRPC_AUTH_MODE"] != config.get("PLATFORM_GRPC_AUTH_MODE"):
        err(f"{name}: PLATFORM_GRPC_AUTH_MODE={env['PLATFORM_GRPC_AUTH_MODE']} ≠ 설정 {config.get('PLATFORM_GRPC_AUTH_MODE')}")
if seen_token == 0:
    err("PLATFORM_GRPC_TOKEN을 받는 서비스가 없음")
if (services["org-service"].get("environment") or {}).get("PLATFORM_GRPC_AUTH_MODE") is None:
    err("org-service에 PLATFORM_GRPC_AUTH_MODE 없음")

# 12) 게이트웨이 헬스 표 — 설치된 것만 주소, 미설치는 빈 값(행 제외). 이관 엔진은 항상 빈 값 (P2-11)
plist = set(products.split(","))
want_health = {
    "WIKI_BACKEND": "wiki" in plist, "COLLABORATION_SERVICE": "wiki" in plist, "ALM_BACKEND": "alm" in plist,
    "BOARD_SERVICE": "board" in plist, "AGENT_SERVICE": "agent" in plist, "DOCS_BACKEND": docs == "on",
    "LOKI": obs == "on", "GRAFANA": obs == "on", "MIGRATION_SERVICE": False,
}
svc_of = {"WIKI_BACKEND": "wiki-backend", "COLLABORATION_SERVICE": "collaboration-service", "ALM_BACKEND": "alm-backend",
          "BOARD_SERVICE": "board-service", "AGENT_SERVICE": "agent-service", "DOCS_BACKEND": "docs-backend",
          "LOKI": "loki", "GRAFANA": "grafana"}
for key, installed in want_health.items():
    v = gw.get(f"HEALTH_URL_{key}")
    if v is None:
        err(f"gateway HEALTH_URL_{key} 없음(게이트웨이 기본값이 미설치 서비스를 가리킴)")
    elif installed and not v.startswith(f"http://{svc_of[key]}:"):
        err(f"gateway HEALTH_URL_{key}={v} (설치됨 — {svc_of[key]} 주소여야 함)")
    elif not installed and v != "":
        err(f"gateway HEALTH_URL_{key}={v} (미설치 — 빈 값이어야 함)")
    if installed and svc_of.get(key) and svc_of[key] not in active:
        err(f"HEALTH_URL_{key}가 가리키는 {svc_of[key]}가 활성 서비스가 아님")

# 13) 비밀값이 프로세스 인수(command·entrypoint)에 렌더되지 않는다 (P2-02)
secret_vals = [v for v in secrets.values() if len(v) >= 12]
for name in active:
    s = services[name]
    argv = json.dumps([s.get("command"), s.get("entrypoint")], ensure_ascii=False)
    for v in secret_vals:
        if v in argv:
            err(f"{name}: command/entrypoint에 비밀값이 렌더됨")
            break
    if "--requirepass" in argv:
        err(f"{name}: --requirepass 인수 사용")
    if "mc alias set" in argv:
        err(f"{name}: mc alias set(비밀번호 인수) 사용")

# 14) Alloy는 이 프로젝트 컨테이너만 (P2-03)
if "alloy" in active:
    alloy_cfg = open(os.path.join(os.environ.get("WB_HOME", "."), "config", "observability", "config.alloy"), encoding="utf-8").read()
    if 'values = ["com.docker.compose.project=workbase"]' not in alloy_cfg:
        err("config.alloy: compose 프로젝트 필터 없음")
    if '".+_default"' in alloy_cfg:
        err("config.alloy: 다른 프로젝트 망(.+_default)을 긁음")

if errors:
    print("\n".join(errors))
    sys.exit(1)
print("ok")
