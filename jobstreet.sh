#!/usr/bin/env bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$HOME/.local/bin:$HOME/bin"
# =============================================================================
# CAREER INTELLIGENCE ENGINE v12.10.2 – CORRECTNESS PATCH
# Architecture: Acquire → Normalize → Observe → Resolve → Infer → Query → Notify
# =============================================================================
# v12.10.2 CHANGES (fixes from v12.10.1 review):
#   C1  _mktemp uses printf -v to assign in parent shell (no subshell)
#   C2  classifier_coverage table: zero-match evidence is recorded as covered
#       → reclassification is bounded and always terminates
#   C3  Reclassification covers subject_type IN ('company','career_phase')
#   C4  _build_job_sql_into takes a caller file (no subshell return)
#   H1  WAL checkpoint: parse returned busy column, not just exit status
#   H2  All reclassification marker writes propagate failure
#   H3  Acquisition fails if all scraper queries fail; dedup errors propagate
#   H4  Playwright required only when CIE_FETCH_DESCRIPTIONS=true (not auto)
#   H5  Numeric validation: positive-only for retries/retention/raw_text
#   H6  Test isolation: CIE_SEND_EMAIL toggle, per-purpose parent dirs
#   H7  Evidence selection pins subject_type='company' AND source_system='JobStreet'
#   H8  Description cache uses CIE_DESC_CACHE_TTL_DAYS (separate policy)
#   H9  Orphan company evidence pruned during maintenance
#   +   --config flag to print resolved paths before running
# =============================================================================

set -Euo pipefail

# -----------------------------------------------------------------------------
# CONFIGURATION (all overridable for disposable-DB tests)
# -----------------------------------------------------------------------------
CIE_DB_DIR="${CIE_DB_DIR:-${HOME}/Documents/bin}"
CIE_DB_NAME="${CIE_DB_NAME:-cie.db}"
CIE_DB_PATH="${CIE_DB_PATH:-${CIE_DB_DIR}/${CIE_DB_NAME}}"
CIE_LOG_DIR="${CIE_LOG_DIR:-${HOME}/scriptlogs/cie}"
CIE_LOCK_FILE="${CIE_LOCK_FILE:-$(dirname "$CIE_DB_PATH")/cie_engine.lock}"
CIE_SCRAPER="${CIE_SCRAPER:-${CIE_DB_DIR}/find_jobs.py}"
CIE_EMAIL_TO="${CIE_EMAIL_TO:-cabpacedilla@gmail.com}"
CIE_SMTP_ACCOUNT="${CIE_SMTP_ACCOUNT:-default}"
CIE_SEND_EMAIL="${CIE_SEND_EMAIL:-true}"
CIE_MAX_RECOMMENDATIONS="${CIE_MAX_RECOMMENDATIONS:-20}"
CIE_CUTOFF_MINUTES="${CIE_CUTOFF_MINUTES:-1440}"
CIE_RETENTION_DAYS="${CIE_RETENTION_DAYS:-365}"
CIE_LOG_RETENTION_DAYS="${CIE_LOG_RETENTION_DAYS:-90}"
CIE_CLASSIFIER_NAME="domain_classifier"
CIE_CLASSIFIER_VERSION="1.1"
CIE_MAX_RETRIES="${CIE_MAX_RETRIES:-5}"
CIE_MIN_SQLITE_VERSION="3.35.0"
CIE_FETCH_DESCRIPTIONS="${CIE_FETCH_DESCRIPTIONS:-auto}"
CIE_MAX_DESC_FETCHES_PER_RUN="${CIE_MAX_DESC_FETCHES_PER_RUN:-200}"
CIE_RAW_TEXT_MAX="${CIE_RAW_TEXT_MAX:-8000}"
CIE_DESC_CACHE_FILE="${CIE_DESC_CACHE_FILE:-${CIE_LOG_DIR}/desc_cache.jsonl}"
CIE_DESC_CACHE_TTL_DAYS="${CIE_DESC_CACHE_TTL_DAYS:-30}"

readonly CIE_EXCLUDE_RE='(junior|\bintern\b|internship|entry.?level|fresh.?grad|trainee|apprentice|\bmanual qa only\b|\bno automation\b|unpaid|commission only|\bus only\b|\bus citizen\b|security clearance|\bts/sci\b|\bc2c\b|\bstaffing agency\b)'

readonly QA_KEYWORDS=(
    "QA" "Quality Assurance" "Quality Engineer" "Test Engineer" "Software Test"
    "SDET" "Software Development Engineer in Test"
    "Automation Test" "Test Automation" "QA Automation" "QA Automation Engineer"
    "Automation Engineer" "Quality Engineering"
    "Senior QA" "Senior Quality Engineer" "Senior SDET" "Senior Test Engineer"
    "Staff SDET" "Principal SDET" "Principal QA"
    "QA Lead" "Test Lead" "Senior QA Lead" "Lead QA Engineer"
    "QA Manager" "Quality Assurance Manager"
    "Test Architect" "QA Architect" "Test Automation Architect"
    "Quality Architect" "Quality Engineering Architect"
    "Hardware QA" "Hardware Test Engineer" "Firmware Test" "Firmware QA"
    "Integration Test" "Integration Test Engineer" "Embedded QA"
    "Systems QA" "Device API" "Contract Testing" "Test Harness"
    "POS" "Point of Sale" "Printer" "Firmware"
    "AMX" "Control System" "AV Integration"
    "AI QA" "ML Test Engineer" "Fintech QA" "Payments QA"
    "pytest" "Test Automation Engineer"
)

LOCK_HELD=false
declare -a CIE_TEMP_FILES=()
declare -A CIE_TAXONOMY=()
declare -A CIE_CLASSIFIERS=()
declare -A CIE_DESC_CACHE=()
declare -A CIE_DESC_AT=()
_desc_cache_loaded=false
_desc_fetch_count=0

# -----------------------------------------------------------------------------
# CONFIG VALIDATION (H5 — positive-only where zero is unsafe)
# -----------------------------------------------------------------------------
_validate_positive_int() {
    local name="$1" val="${!1}"
    [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1 )) || {
        echo "ERROR: $name must be a positive integer, got '$val'" >&2; exit 1
    }
}
_validate_nonnegative_int() {
    local name="$1" val="${!1}"
    [[ "$val" =~ ^[0-9]+$ ]] || {
        echo "ERROR: $name must be a non-negative integer, got '$val'" >&2; exit 1
    }
}
_validate_config() {
    _validate_positive_int CIE_MAX_RETRIES
    _validate_positive_int CIE_RETENTION_DAYS
    _validate_positive_int CIE_RAW_TEXT_MAX
    _validate_positive_int CIE_MAX_RECOMMENDATIONS
    _validate_nonnegative_int CIE_CUTOFF_MINUTES
    _validate_nonnegative_int CIE_LOG_RETENTION_DAYS
    _validate_nonnegative_int CIE_MAX_DESC_FETCHES_PER_RUN
    _validate_nonnegative_int CIE_DESC_CACHE_TTL_DAYS
    case "$CIE_FETCH_DESCRIPTIONS" in
        auto|true|false) ;;
        *) echo "ERROR: CIE_FETCH_DESCRIPTIONS must be auto|true|false, got '$CIE_FETCH_DESCRIPTIONS'" >&2; exit 1 ;;
    esac
    case "$CIE_SEND_EMAIL" in true|false) ;; *) echo "ERROR: CIE_SEND_EMAIL must be true|false" >&2; exit 1 ;; esac
}
_validate_config

# -----------------------------------------------------------------------------
# --config flag (print resolved paths before running)
# -----------------------------------------------------------------------------
if [[ "${1:-}" == "--config" ]]; then
    echo "CIE_DB_PATH=$CIE_DB_PATH"
    echo "CIE_LOCK_FILE=$CIE_LOCK_FILE"
    echo "CIE_LOG_DIR=$CIE_LOG_DIR"
    echo "CIE_DESC_CACHE_FILE=$CIE_DESC_CACHE_FILE"
    echo "CIE_SCRAPER=$CIE_SCRAPER"
    echo "CIE_SEND_EMAIL=$CIE_SEND_EMAIL"
    echo "CIE_FETCH_DESCRIPTIONS=$CIE_FETCH_DESCRIPTIONS"
    echo "CIE_CLASSIFIER_VERSION=$CIE_CLASSIFIER_VERSION"
    exit 0
fi

mkdir -p "$(dirname "$CIE_DB_PATH")" "$CIE_LOG_DIR" "$(dirname "$CIE_LOCK_FILE")"

# -----------------------------------------------------------------------------
# C1 — _mktemp assigns in parent shell via printf -v
# -----------------------------------------------------------------------------
_mktemp() {
    local __var="$1"
    local f
    f=$(mktemp) || return 1
    CIE_TEMP_FILES+=("$f")
    printf -v "$__var" '%s' "$f"
    return 0
}
_cleanup_temp_files() {
    local f
    if [[ ${#CIE_TEMP_FILES[@]} -gt 0 ]]; then
        for f in "${CIE_TEMP_FILES[@]}"; do
            [[ -n "$f" && -f "$f" ]] && rm -f "$f" 2>/dev/null || true
        done
    fi
    CIE_TEMP_FILES=()
}

# -----------------------------------------------------------------------------
# DEPENDENCY CHECK (H4 — Playwright only when CIE_FETCH_DESCRIPTIONS=true)
# -----------------------------------------------------------------------------
_check_dependencies() {
    local deps=("sqlite3" "jq" "perl" "flock" "msmtp" "gawk" "md5sum" "python3")
    local missing=() cmd
    for cmd in "${deps[@]}"; do command -v "$cmd" &>/dev/null || missing+=("$cmd"); done
    [[ ${#missing[@]} -gt 0 ]] && { echo "ERROR: missing deps: ${missing[*]}" >&2; exit 1; }
    [[ -f "$CIE_SCRAPER" ]] || { echo "ERROR: scraper not found: $CIE_SCRAPER" >&2; exit 1; }
    if [[ "$CIE_FETCH_DESCRIPTIONS" == "true" ]]; then
        python3 -c "import playwright" 2>/dev/null || {
            echo "ERROR: CIE_FETCH_DESCRIPTIONS=true but Playwright missing." >&2
            echo "       pip install playwright && playwright install chromium" >&2
            exit 1
        }
    fi
}
_check_dependencies

# -----------------------------------------------------------------------------
# SQLITE + JSON SUPPORT
# -----------------------------------------------------------------------------
_check_sqlite_version() {
    local version
    version=$(sqlite3 ":memory:" "SELECT sqlite_version();" 2>/dev/null) || { echo "ERROR: sqlite3 not working." >&2; exit 1; }
    awk -v req="$CIE_MIN_SQLITE_VERSION" -v ver="$version" 'BEGIN{
        split(ver,a,"."); split(req,b,".");
        for(i=1;i<=3;i++){ a[i]+=0; b[i]+=0;
            if(a[i]<b[i]) exit 1; if(a[i]>b[i]) exit 0 }
        exit 0
    }' || { echo "ERROR: SQLite $version < required $CIE_MIN_SQLITE_VERSION" >&2; exit 1; }
    local json_ok
    json_ok=$(sqlite3 ":memory:" "SELECT json_valid('{}') AND json_extract('{\"a\":1}', '\$.a') = 1;" 2>/dev/null)
    [[ "$json_ok" == "1" ]] || { echo "ERROR: SQLite JSON1 extension unavailable." >&2; exit 1; }
}

# -----------------------------------------------------------------------------
# HELPERS
# -----------------------------------------------------------------------------
log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
    echo "$msg" >&2
    echo "$msg" >> "${CIE_LOG_DIR}/cie_$(date +%Y%m%d).log"
}
sql_quote() { printf '%s' "$1" | sed "s/'/''/g"; }

_acquire_lock() {
    exec 200>"$CIE_LOCK_FILE"
    flock -n 200 || { log "ERROR: Another instance is running. Exiting."; return 1; }
    LOCK_HELD=true; log "Lock acquired."
}
_release_lock() {
    if $LOCK_HELD; then
        flock -u 200 2>/dev/null || true
        exec 200>&- 2>/dev/null || true
        LOCK_HELD=false; log "Lock released."
    fi
}

_cache_taxonomy() {
    CIE_TAXONOMY=()
    while IFS='|' read -r id name; do
        [[ -n "$name" ]] && CIE_TAXONOMY["$name"]="$id"
    done < <(sqlite3 "$CIE_DB_PATH" "SELECT id, name FROM taxonomy;")
}
_cache_classifiers() {
    CIE_CLASSIFIERS=()
    while IFS='|' read -r id name version; do
        [[ -n "$name" ]] && CIE_CLASSIFIERS["$name|$version"]="$id"
    done < <(sqlite3 "$CIE_DB_PATH" "SELECT id, name, version FROM classifiers;")
}
_get_concept_id() { echo "${CIE_TAXONOMY[$1]:-}"; }
_get_classifier_id() { echo "${CIE_CLASSIFIERS["$1|$2"]:-}"; }

# -----------------------------------------------------------------------------
# MIGRATION
# -----------------------------------------------------------------------------
_apply_migration() {
    local version="$1" sql="$2"
    if [[ -n "$(sqlite3 "$CIE_DB_PATH" "SELECT 1 FROM schema_version WHERE version='$version';" 2>/dev/null)" ]]; then
        return 0
    fi
    local cleaned_sql
    cleaned_sql=$(echo "$sql" | sed 's/--.*$//g' | perl -0777 -pe 's/\/\*.*?\*\///gs')
    if echo "$cleaned_sql" | grep -qiE '\<(BEGIN|COMMIT|ROLLBACK)\>'; then
        log "ERROR: Migration $version contains transaction control statements."; exit 1
    fi
    local mlog; _mktemp mlog || exit 1
    log "Applying migration $version"
    if sqlite3 "$CIE_DB_PATH" <<EOF 2> "$mlog"
.bail on
.timeout 5000
BEGIN;
$sql;
INSERT INTO schema_version (version, applied_at) VALUES ('$version', datetime('now'));
COMMIT;
EOF
    then
        rm -f "$mlog"
        log "Migration $version applied."
    else
        log "ERROR: Migration $version failed: $(cat "$mlog")"
        rm -f "$mlog"; exit 1
    fi
}

# -----------------------------------------------------------------------------
# DATABASE INIT
# -----------------------------------------------------------------------------
_db_init() {
    log "Initialising database..."
    _check_sqlite_version

    sqlite3 "$CIE_DB_PATH" <<'EOF' || { log "ERROR: base schema creation failed."; exit 1; }
.bail on
PRAGMA journal_mode=WAL;
PRAGMA synchronous=NORMAL;
PRAGMA foreign_keys=ON;
PRAGMA busy_timeout=5000;
CREATE TABLE IF NOT EXISTS schema_version (version TEXT PRIMARY KEY, applied_at TEXT);
CREATE TABLE IF NOT EXISTS data_bootstrap (key TEXT PRIMARY KEY, value TEXT);
EOF

    sqlite3 "$CIE_DB_PATH" "PRAGMA wal_checkpoint(PASSIVE);" >/dev/null 2>&1 || true
    local integrity
    integrity=$(sqlite3 "$CIE_DB_PATH" "PRAGMA integrity_check;" 2>/dev/null)
    [[ "$integrity" == "ok" ]] || { log "ERROR: Database integrity check failed: $integrity"; exit 1; }

    _apply_migration "001" "
CREATE TABLE IF NOT EXISTS taxonomy (id INTEGER PRIMARY KEY, concept_type TEXT NOT NULL, name TEXT NOT NULL UNIQUE);
CREATE TABLE IF NOT EXISTS classifiers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, version TEXT NOT NULL, rule_hash TEXT, description TEXT, created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP, UNIQUE(name, version));
CREATE TABLE IF NOT EXISTS companies (id INTEGER PRIMARY KEY, name TEXT UNIQUE NOT NULL, website TEXT, first_seen TIMESTAMP, last_seen TIMESTAMP);
CREATE TABLE IF NOT EXISTS evidence (id INTEGER PRIMARY KEY, subject_type TEXT NOT NULL, subject_id INTEGER NOT NULL, source_system TEXT NOT NULL, source_type TEXT NOT NULL, source_url TEXT, captured_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP, raw_text TEXT NOT NULL, UNIQUE(subject_type, subject_id, source_url, raw_text));
CREATE TABLE IF NOT EXISTS observations (id INTEGER PRIMARY KEY, evidence_id INTEGER NOT NULL, classifier_id INTEGER NOT NULL, observation_type TEXT NOT NULL, matched_text TEXT NOT NULL, UNIQUE(evidence_id, classifier_id, observation_type, matched_text), FOREIGN KEY(evidence_id) REFERENCES evidence(id) ON DELETE CASCADE);
CREATE TABLE IF NOT EXISTS resolutions (id INTEGER PRIMARY KEY, observation_id INTEGER NOT NULL, concept_id INTEGER NOT NULL, resolver_version TEXT NOT NULL, taxonomy_version TEXT NOT NULL, resolved_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP, UNIQUE(observation_id, concept_id), FOREIGN KEY(observation_id) REFERENCES observations(id) ON DELETE CASCADE, FOREIGN KEY(concept_id) REFERENCES taxonomy(id));
CREATE TABLE IF NOT EXISTS career_phases (id INTEGER PRIMARY KEY, company TEXT, role TEXT, years TEXT, context TEXT, UNIQUE(company, role, years));
CREATE TABLE IF NOT EXISTS jobs (id TEXT PRIMARY KEY, evidence_id INTEGER NOT NULL, company_id INTEGER NOT NULL, posted_date TIMESTAMP, seen_date TIMESTAMP DEFAULT CURRENT_TIMESTAMP, FOREIGN KEY(evidence_id) REFERENCES evidence(id) ON DELETE CASCADE, FOREIGN KEY(company_id) REFERENCES companies(id) ON DELETE CASCADE);
CREATE TABLE IF NOT EXISTS events (id INTEGER PRIMARY KEY, timestamp TIMESTAMP DEFAULT CURRENT_TIMESTAMP, event_type TEXT NOT NULL, subject_type TEXT, subject_id TEXT, payload TEXT);
CREATE TABLE IF NOT EXISTS unknown_observations (id INTEGER PRIMARY KEY, observation_id INTEGER NOT NULL UNIQUE, matched_text TEXT, reason TEXT, seen_count INTEGER DEFAULT 1, last_seen TIMESTAMP DEFAULT CURRENT_TIMESTAMP, FOREIGN KEY(observation_id) REFERENCES observations(id) ON DELETE CASCADE);
CREATE TABLE IF NOT EXISTS maintenance_state (key TEXT PRIMARY KEY, value TEXT);
"

    _apply_migration "002" "
INSERT INTO taxonomy (concept_type, name) VALUES
('industry','Medical Devices'),('industry','Consumer Electronics'),('industry','Industrial Automation'),('industry','Semiconductor'),('industry','FinTech'),('industry','Enterprise Software'),
('domain','Embedded'),('domain','Robotics'),('domain','Firmware'),('domain','Hardware-Integration'),('domain','AI'),('domain','Computer Vision'),('domain','IoT'),('domain','Cloud'),
('platform','Linux'),('platform','RTOS'),('platform','Android'),
('framework','ROS'),('framework','TensorFlow'),('framework','Qt'),
('technology','Python'),('technology','C++'),('technology','Java'),('technology','Bash'),('technology','SQL'),('technology','Selenium'),('technology','Cypress'),('technology','Docker'),
('capability','Root Cause Analysis'),('capability','Combinatorial Testing'),('capability','State Transition Testing'),('capability','Risk-Based Testing'),('capability','System Diagnostics'),('capability','Performance Testing'),('capability','Security Testing'),('capability','Hardware Diagnostics'),
('regulation','FDA'),('regulation','HIPAA'),('regulation','IEC62304')
ON CONFLICT(name) DO NOTHING;
"

    _apply_migration "003" "
INSERT INTO classifiers (name, version, rule_hash, description) VALUES
('domain_classifier','1.0','sha256-abc123','Original pattern-based domain detection'),
('tech_classifier','1.0','sha256-def456','Pattern-based technology detection'),
('capability_classifier','1.0','sha256-ghi789','Pattern-based capability detection'),
('industry_classifier','1.0','sha256-jkl012','Pattern-based industry detection')
ON CONFLICT(name, version) DO NOTHING;
"

    _apply_migration "004" "
INSERT INTO career_phases (company, role, years, context) VALUES
('Lexmark','Software Systems Tester','2003-2006','Printer firmware testing, memory leak detection, combinatorial testing, requirements-based testing, embedded systems, C, USB'),
('NCR','Software Tester','2017-2018','POS hardware-software integration, scanners, touch-panels, payment logic, combinatorial test design, race conditions'),
('InspireX','Senior QA Engineer','2025-Present','AMX programming, audio/video device APIs, AI services, Bash/Python automation, system logs, hardware-software state transitions'),
('Evo Tech','Senior QA Engineer','2024-2025','API testing, SQL data validation, end-to-end testing, root cause analysis, Selenium, Cypress'),
('23point5','QA Engineer','2023-2024','E-commerce testing, cart and payment flows, risk-based testing, Selenium, Python'),
('Accenture','Test Engineering Analyst','2019-2020','Functional and performance testing, Salesforce, telecom enterprise, automation, JMeter'),
('SAAD Hospital','IT Help Desk','2007-2012','Tier 1/2 support, proactive monitoring, preventive maintenance, incident reduction')
ON CONFLICT(company, role, years) DO NOTHING;
"

    _apply_migration "005" "
CREATE INDEX IF NOT EXISTS idx_obs_evidence ON observations(evidence_id);
CREATE INDEX IF NOT EXISTS idx_obs_classifier ON observations(classifier_id);
CREATE INDEX IF NOT EXISTS idx_res_observation ON resolutions(observation_id);
CREATE INDEX IF NOT EXISTS idx_res_concept ON resolutions(concept_id);
CREATE INDEX IF NOT EXISTS idx_evidence_subject ON evidence(subject_type, subject_id);
CREATE INDEX IF NOT EXISTS idx_jobs_company ON jobs(company_id);
CREATE INDEX IF NOT EXISTS idx_companies_name ON companies(name);
CREATE INDEX IF NOT EXISTS idx_taxonomy_name ON taxonomy(name);
CREATE INDEX IF NOT EXISTS idx_events_type_time ON events(event_type, timestamp);
"

    _apply_migration "006" "
CREATE VIEW IF NOT EXISTS company_knowledge AS
SELECT c.id AS company_id, c.name AS company_name, r.concept_id, t.name AS concept_name, t.concept_type,
       COUNT(DISTINCT o.id) AS observation_count, MAX(e.captured_at) AS last_seen,
       COUNT(DISTINCT o.classifier_id) AS classifier_count
FROM companies c
JOIN evidence e ON e.subject_type = 'company' AND e.subject_id = c.id
JOIN observations o ON o.evidence_id = e.id
JOIN resolutions r ON r.observation_id = o.id
JOIN taxonomy t ON t.id = r.concept_id
GROUP BY c.id, r.concept_id;

CREATE VIEW IF NOT EXISTS career_knowledge AS
SELECT cp.id AS phase_id, cp.company AS career_company, r.concept_id, t.name AS concept_name, t.concept_type,
       COUNT(DISTINCT o.id) AS observation_count, COUNT(DISTINCT o.classifier_id) AS classifier_count
FROM career_phases cp
JOIN evidence e ON e.subject_type = 'career_phase' AND e.subject_id = cp.id
JOIN observations o ON o.evidence_id = e.id
JOIN resolutions r ON r.observation_id = o.id
JOIN taxonomy t ON t.id = r.concept_id
GROUP BY cp.id, r.concept_id;
"

    _apply_migration "007" "
INSERT OR IGNORE INTO taxonomy (concept_type, name) VALUES
('domain','QA'),('domain','Software Testing'),('domain','Automation'),
('technology','API'),('technology','Automation');
"

    _apply_migration "008" "
INSERT OR IGNORE INTO career_phases (company, role, years, context) VALUES
('TimeRiver Design','QA Lead','2021-2023','QA leadership, test planning, team coordination, documentation, Markdown/HTML knowledge bases'),
('Aktus Global','Process QA / Scrum Master','2016-2017','Process quality, Agile coordination, Scrum Master');
DELETE FROM data_bootstrap WHERE key='career_imported';
"

    _apply_migration "009" "
ALTER TABLE jobs ADD COLUMN title TEXT;
UPDATE jobs SET title = (
  SELECT json_extract(e.payload, '\$.title') FROM events e
  WHERE e.event_type='JobObserved' AND e.subject_type='job' AND e.subject_id=jobs.id
  LIMIT 1
) WHERE title IS NULL;
"

    _apply_migration "010" "
INSERT OR IGNORE INTO taxonomy (concept_type, name) VALUES
('product','POS System'),('product','Printer'),('product','Scanner'),('product','Payment System'),
('product','AMX Control System'),
('framework','pytest'),('technology','Postman'),('technology','JavaScript'),
('technology','Jenkins'),('technology','CircleCI');
"

    _apply_migration "011" "
INSERT INTO classifiers (name, version, rule_hash, description) VALUES
('domain_classifier','1.1','sha256-v11-gawk-y-boundary','Gawk \\y boundaries + product taxonomy + pytest/AMX/Postman/JS/Jenkins/CircleCI')
ON CONFLICT(name, version) DO NOTHING;
"

    # v12.10.2 / C2 — coverage table; seed from existing 1.1 observations
    _apply_migration "012" "
CREATE TABLE IF NOT EXISTS classifier_coverage (
    evidence_id INTEGER NOT NULL,
    classifier_id INTEGER NOT NULL,
    processed_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (evidence_id, classifier_id),
    FOREIGN KEY (evidence_id) REFERENCES evidence(id) ON DELETE CASCADE,
    FOREIGN KEY (classifier_id) REFERENCES classifiers(id)
);
CREATE INDEX IF NOT EXISTS idx_cov_classifier ON classifier_coverage(classifier_id);
INSERT OR IGNORE INTO classifier_coverage (evidence_id, classifier_id)
  SELECT DISTINCT o.evidence_id, o.classifier_id
  FROM observations o
  JOIN classifiers c ON c.id = o.classifier_id
  WHERE c.name='domain_classifier' AND c.version='1.1';
"

    _cache_taxonomy
    _cache_classifiers

    # Career import (only runs once per DB)
    if ! sqlite3 "$CIE_DB_PATH" "SELECT 1 FROM data_bootstrap WHERE key='career_imported';" | grep -q 1; then
        log "Importing career phases..."
        sqlite3 "$CIE_DB_PATH" <<'EOFSQL' || { log "ERROR: career phases import failed."; exit 1; }
.bail on
BEGIN;
INSERT OR IGNORE INTO evidence (subject_type, subject_id, source_system, source_type, raw_text)
SELECT 'career_phase', id, 'manual', 'resume', context || ' ' || company || ' ' || role
FROM career_phases;
COMMIT;
EOFSQL
        sqlite3 "$CIE_DB_PATH" "INSERT INTO data_bootstrap (key, value) VALUES ('career_imported', datetime('now'));"
    fi

    _resolve_pending_unknowns || log "WARNING: could not resolve pending unknowns."
    _reclassify_pending || log "WARNING: reclassification incomplete (will retry next run)."

    log "Database ready."
}

# -----------------------------------------------------------------------------
# CLASSIFIER v1.1 (AMX split into its own product concept)
# -----------------------------------------------------------------------------
_classify_text_awk() {
    local text="$1"
    gawk '
    BEGIN {
        regex[0]="(embedded|firmware|driver|rtos|microcontroller|\\yarm\\y|\\yspi\\y|\\yi2c\\y|\\yuart\\y|\\ycan\\y|bootloader)"; type[0]="domain"; concept[0]="Embedded"
        regex[1]="(robot|robotic|motion control|autonomous|\\yros\\y|computer vision|vision system|motor control|servo|actuator)"; type[1]="domain"; concept[1]="Robotics"
        regex[2]="(firmware|driver|memory leak|memory corruption|out.of.memory|bootloader|register map|register-level)"; type[2]="domain"; concept[2]="Firmware"
        regex[3]="(hardware integration|device api|system integration|hardware validation|hardware-software|hardware test|touch panel|scanner|printer|sensor|control system)"; type[3]="domain"; concept[3]="Hardware-Integration"
        regex[4]="(\\yai\\y|machine learning|\\yllm\\y|computer vision|\\ynlp\\y|inference|model training|tensorflow|pytorch)"; type[4]="domain"; concept[4]="AI"
        regex[5]="\\ylinux\\y"; type[5]="technology"; concept[5]="Linux"
        regex[6]="\\ypython\\y"; type[6]="technology"; concept[6]="Python"
        regex[7]="\\ybash\\y"; type[7]="technology"; concept[7]="Bash"
        regex[8]="\\ysql\\y"; type[8]="technology"; concept[8]="SQL"
        regex[9]="\\yselenium\\y"; type[9]="technology"; concept[9]="Selenium"
        regex[10]="\\ycypress\\y"; type[10]="technology"; concept[10]="Cypress"
        regex[11]="\\ydocker\\y"; type[11]="technology"; concept[11]="Docker"
        regex[12]="(c\\+\\+|\\ycpp\\y)"; type[12]="technology"; concept[12]="C++"
        regex[13]="\\yjava\\y"; type[13]="technology"; concept[13]="Java"
        regex[14]="\\yros\\y"; type[14]="technology"; concept[14]="ROS"
        regex[15]="(root cause analysis|root-cause|\\yrca\\y)"; type[15]="capability"; concept[15]="Root Cause Analysis"
        regex[16]="(combinatorial testing|pairwise|pair-wise)"; type[16]="capability"; concept[16]="Combinatorial Testing"
        regex[17]="(state transition|state-machine)"; type[17]="capability"; concept[17]="State Transition Testing"
        regex[18]="(risk-based testing|risk based|risk-based)"; type[18]="capability"; concept[18]="Risk-Based Testing"
        regex[19]="(diagnostics|system logs|log analysis|journald|dmesg|auditd)"; type[19]="capability"; concept[19]="System Diagnostics"
        regex[20]="(performance testing|load testing|\\yjmeter\\y)"; type[20]="capability"; concept[20]="Performance Testing"
        regex[21]="(security testing|penetration testing)"; type[21]="capability"; concept[21]="Security Testing"
        regex[22]="(hardware diagnostics|hardware debug)"; type[22]="capability"; concept[22]="Hardware Diagnostics"
        regex[23]="\\ypos\\y"; type[23]="product"; concept[23]="POS System"
        regex[24]="(printer|printing)"; type[24]="product"; concept[24]="Printer"
        regex[25]="(scanner|scanning)"; type[25]="product"; concept[25]="Scanner"
        regex[26]="(payment|payments|payroll)"; type[26]="product"; concept[26]="Payment System"
        regex[27]="(medical device|diagnostic|healthcare|clinical|radiology|patient)"; type[27]="industry"; concept[27]="Medical Devices"
        regex[28]="(consumer electronics|appliance|gadget)"; type[28]="industry"; concept[28]="Consumer Electronics"
        regex[29]="(industrial automation|manufacturing|factory|\\yplc\\y|scada)"; type[29]="industry"; concept[29]="Industrial Automation"
        regex[30]="(semiconductor|\\ychip\\y|\\yasic\\y|\\yfpga\\y|silicon|wafer)"; type[30]="industry"; concept[30]="Semiconductor"
        regex[31]="(payment|banking|financial|fintech|\\yatm\\y|wallet)"; type[31]="industry"; concept[31]="FinTech"
        regex[32]="(enterprise|saas|\\yerp\\y|\\ycrm\\y|salesforce|oracle|\\ysap\\y)"; type[32]="industry"; concept[32]="Enterprise Software"
        regex[33]="\\yqa\\y"; type[33]="domain"; concept[33]="QA"
        regex[34]="\\ytest\\y"; type[34]="domain"; concept[34]="Software Testing"
        regex[35]="\\yautomation\\y"; type[35]="domain"; concept[35]="Automation"
        regex[36]="\\yapi\\y"; type[36]="technology"; concept[36]="API"
        regex[37]="\\ypytest\\y"; type[37]="framework"; concept[37]="pytest"
        regex[38]="\\ypostman\\y"; type[38]="technology"; concept[38]="Postman"
        regex[39]="\\yjavascript\\y"; type[39]="technology"; concept[39]="JavaScript"
        regex[40]="\\yjenkins\\y"; type[40]="technology"; concept[40]="Jenkins"
        regex[41]="\\ycircleci\\y"; type[41]="technology"; concept[41]="CircleCI"
        regex[42]="(\\yamx\\y|amx programming|amx control)"; type[42]="product"; concept[42]="AMX Control System"
        total = 43
    }
    {
        delete seen
        txt = tolower($0)
        for (i = 0; i < total; i++) {
            if (match(txt, regex[i])) {
                key = type[i] "|" concept[i]
                if (!seen[key]) { seen[key]=1; print type[i] "|" concept[i] }
            }
        }
    }
    ' <<< "$text" 2>/dev/null
}

# -----------------------------------------------------------------------------
# CAREER CLASSIFICATION (writes coverage)
# -----------------------------------------------------------------------------
_classify_career_evidence_batch() {
    local classifier_id
    classifier_id=$(_get_classifier_id "$CIE_CLASSIFIER_NAME" "$CIE_CLASSIFIER_VERSION")
    [[ -z "$classifier_id" ]] && { log "ERROR: classifier not found"; return 1; }

    local rows
    rows=$(sqlite3 -separator $'\x1f' "$CIE_DB_PATH" "SELECT id, raw_text FROM evidence WHERE subject_type='career_phase';") || {
        log "ERROR: failed to query career evidence."; return 1
    }

    local sql_file
    _mktemp sql_file || return 1
    while IFS=$'\x1f' read -r eid raw; do
        [[ -z "$eid" ]] && continue
        cat >> "$sql_file" <<SQLEOF
INSERT OR IGNORE INTO classifier_coverage (evidence_id, classifier_id)
  VALUES ($eid, $classifier_id);
SQLEOF
        local classes; classes=$(_classify_text_awk "$raw")
        [[ -z "$classes" ]] && continue
        while IFS='|' read -r obs_type concept; do
            [[ -z "$concept" ]] && continue
            local concept_id; concept_id=$(_get_concept_id "$concept")
            cat >> "$sql_file" <<SQLEOF
INSERT INTO observations (evidence_id, classifier_id, observation_type, matched_text)
  VALUES ($eid, $classifier_id, '$obs_type', '$(sql_quote "$concept")')
  ON CONFLICT(evidence_id, classifier_id, observation_type, matched_text) DO NOTHING;
SQLEOF
            if [[ -n "$concept_id" ]]; then
                cat >> "$sql_file" <<SQLEOF
INSERT INTO resolutions (observation_id, concept_id, resolver_version, taxonomy_version)
  SELECT o.id, $concept_id, 'resolver_v1', 'taxonomy_v1' FROM observations o
  WHERE o.evidence_id=$eid AND o.classifier_id=$classifier_id
    AND o.observation_type='$obs_type' AND o.matched_text='$(sql_quote "$concept")'
  ON CONFLICT(observation_id, concept_id) DO NOTHING;
SQLEOF
            fi
        done <<< "$classes"
    done <<< "$rows"

    if [[ -s "$sql_file" ]]; then
        _execute_transaction "$sql_file" "career_import" || { rm -f "$sql_file"; return 1; }
    fi
    rm -f "$sql_file"; return 0
}

# -----------------------------------------------------------------------------
# RESOLVE PENDING UNKNOWNS
# -----------------------------------------------------------------------------
_resolve_pending_unknowns() {
    local resolved
    resolved=$(sqlite3 "$CIE_DB_PATH" <<'EOF' 2>&1
.bail on
.timeout 5000
INSERT INTO resolutions (observation_id, concept_id, resolver_version, taxonomy_version)
SELECT uo.observation_id, t.id, 'resolver_v1', 'taxonomy_v1'
FROM unknown_observations uo
JOIN taxonomy t ON t.name = uo.matched_text
WHERE NOT EXISTS (SELECT 1 FROM resolutions r WHERE r.observation_id = uo.observation_id);
SELECT changes();
EOF
    ) || { log "ERROR: _resolve_pending_unknowns failed: $resolved"; return 1; }
    [[ -n "$resolved" && "$resolved" -gt 0 ]] && log "Resolved $resolved previously-unknown observations."
    sqlite3 "$CIE_DB_PATH" <<'EOF' 2>&1 || { log "ERROR: unknown_observations cleanup failed."; return 1; }
.bail on
.timeout 5000
DELETE FROM unknown_observations WHERE observation_id IN (SELECT observation_id FROM resolutions);
EOF
    return 0
}

# -----------------------------------------------------------------------------
# RECLASSIFY PENDING (coverage-based; company + career_phase)
# -----------------------------------------------------------------------------
_reclassify_pending() {
    local clf_id
    clf_id=$(_get_classifier_id "$CIE_CLASSIFIER_NAME" "$CIE_CLASSIFIER_VERSION")
    [[ -z "$clf_id" ]] && { log "ERROR: classifier not cached"; return 1; }

    local pending
    pending=$(sqlite3 "$CIE_DB_PATH" "
        SELECT COUNT(*) FROM evidence e
        WHERE e.subject_type IN ('company', 'career_phase')
          AND NOT EXISTS (
              SELECT 1 FROM classifier_coverage cc
              WHERE cc.evidence_id = e.id AND cc.classifier_id = $clf_id
          );
    ") || { log "ERROR: could not count pending"; return 1; }

    if [[ -z "$pending" || "$pending" -eq 0 ]]; then
        log "Reclassification: none pending."
        sqlite3 "$CIE_DB_PATH" "INSERT OR REPLACE INTO data_bootstrap (key,value) VALUES ('reclassified_v_${CIE_CLASSIFIER_VERSION}', datetime('now'));" || {
            log "ERROR: failed to write reclassification marker."
            return 1
        }
        return 0
    fi

    log "Reclassifying up to 500 of $pending evidence rows with classifier $CIE_CLASSIFIER_NAME/$CIE_CLASSIFIER_VERSION..."
    local rows
    rows=$(sqlite3 -separator $'\x1f' "$CIE_DB_PATH" "
        SELECT e.id, e.raw_text FROM evidence e
        WHERE e.subject_type IN ('company', 'career_phase')
          AND NOT EXISTS (
              SELECT 1 FROM classifier_coverage cc
              WHERE cc.evidence_id = e.id AND cc.classifier_id = $clf_id
          )
        ORDER BY e.id LIMIT 500;
    ") || { log "ERROR: could not load evidence for reclassification."; return 1; }

    local sql_file
    _mktemp sql_file || return 1
    local count=0
    while IFS=$'\x1f' read -r eid raw; do
        [[ -z "$eid" ]] && continue
        cat >> "$sql_file" <<SQLEOF
INSERT OR IGNORE INTO classifier_coverage (evidence_id, classifier_id)
  VALUES ($eid, $clf_id);
SQLEOF
        local classes; classes=$(_classify_text_awk "$raw")
        if [[ -n "$classes" ]]; then
            while IFS='|' read -r obs_type concept; do
                [[ -z "$concept" ]] && continue
                local concept_id; concept_id=$(_get_concept_id "$concept")
                cat >> "$sql_file" <<SQLEOF
INSERT INTO observations (evidence_id, classifier_id, observation_type, matched_text)
  VALUES ($eid, $clf_id, '$obs_type', '$(sql_quote "$concept")')
  ON CONFLICT(evidence_id, classifier_id, observation_type, matched_text) DO NOTHING;
SQLEOF
                if [[ -n "$concept_id" ]]; then
                    cat >> "$sql_file" <<SQLEOF
INSERT INTO resolutions (observation_id, concept_id, resolver_version, taxonomy_version)
  SELECT o.id, $concept_id, 'resolver_v1', 'taxonomy_v1' FROM observations o
  WHERE o.evidence_id=$eid AND o.classifier_id=$clf_id
    AND o.observation_type='$obs_type' AND o.matched_text='$(sql_quote "$concept")'
  ON CONFLICT(observation_id, concept_id) DO NOTHING;
SQLEOF
                fi
            done <<< "$classes"
        fi
        count=$((count+1))
    done <<< "$rows"

    if [[ -s "$sql_file" ]]; then
        _execute_transaction "$sql_file" "reclassify_v_${CIE_CLASSIFIER_VERSION}" || {
            rm -f "$sql_file"; return 1
        }
    fi
    rm -f "$sql_file"

    local remaining
    remaining=$(sqlite3 "$CIE_DB_PATH" "
        SELECT COUNT(*) FROM evidence e
        WHERE e.subject_type IN ('company', 'career_phase')
          AND NOT EXISTS (
              SELECT 1 FROM classifier_coverage cc
              WHERE cc.evidence_id = e.id AND cc.classifier_id = $clf_id
          );
    ") || { log "ERROR: could not recount pending"; return 1; }

    log "Reclassified $count evidence rows this batch; $remaining remaining."
    if [[ "$remaining" -eq 0 ]]; then
        sqlite3 "$CIE_DB_PATH" "INSERT OR REPLACE INTO data_bootstrap (key,value) VALUES ('reclassified_v_${CIE_CLASSIFIER_VERSION}', datetime('now'));" || {
            log "ERROR: failed to write reclassification marker."
            return 1
        }
    fi
    return 0
}

# -----------------------------------------------------------------------------
# DESCRIPTION CACHE (separate TTL from log retention)
# -----------------------------------------------------------------------------
_load_desc_cache() {
    _desc_cache_loaded=true
    [[ -f "$CIE_DESC_CACHE_FILE" ]] || return 0
    local cutoff_epoch=$(( $(date +%s) - CIE_DESC_CACHE_TTL_DAYS * 86400 ))
    local url desc ts fe
    while IFS= read -r json_line; do
        url=$(jq -r '.url // empty' <<<"$json_line" 2>/dev/null) || continue
        desc=$(jq -r '.description // empty' <<<"$json_line" 2>/dev/null) || continue
        ts=$(jq -r '.fetched_at // empty' <<<"$json_line" 2>/dev/null) || continue
        [[ -z "$url" || -z "$desc" ]] && continue
        fe=0
        [[ -n "$ts" ]] && fe=$(date -d "$ts" +%s 2>/dev/null || echo 0)
        [[ $fe -gt 0 && $fe -lt $cutoff_epoch ]] && continue
        CIE_DESC_CACHE["$url"]="$desc"
        CIE_DESC_AT["$url"]="${fe:-$(date +%s)}"
    done < "$CIE_DESC_CACHE_FILE"
    log "Description cache: ${#CIE_DESC_CACHE[@]} entries."
}

_save_desc_cache() {
    $_desc_cache_loaded || return 0
    local tmp="${CIE_DESC_CACHE_FILE}.tmp.$$"
    : > "$tmp"
    local url desc at ts
    for url in "${!CIE_DESC_CACHE[@]}"; do
        desc="${CIE_DESC_CACHE[$url]}"
        [[ -z "$desc" ]] && continue
        at="${CIE_DESC_AT[$url]:-$(date +%s)}"
        ts=$(date -u -d "@$at" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)
        jq -c -n --arg url "$url" --arg desc "$desc" --arg ts "$ts" \
            '{url:$url, description:$desc, fetched_at:$ts}' >> "$tmp"
    done
    mv "$tmp" "$CIE_DESC_CACHE_FILE"
}

# -----------------------------------------------------------------------------
# DESCRIPTION FETCHER (Playwright — only used when CIE_FETCH_DESCRIPTIONS != false)
# -----------------------------------------------------------------------------
_fetch_description_playwright() {
    local url="$1"
    [[ -z "$url" ]] && { echo ""; return 0; }
    if [[ -n "${CIE_DESC_CACHE[$url]:-}" ]]; then echo "${CIE_DESC_CACHE[$url]}"; return 0; fi
    if [[ $_desc_fetch_count -ge $CIE_MAX_DESC_FETCHES_PER_RUN ]]; then echo ""; return 0; fi

    local desc
    desc=$(python3 - "$url" <<'PYEOF' 2>/dev/null
import sys, re
url = sys.argv[1]
try:
    from playwright.sync_api import sync_playwright
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True)
        try:
            page = browser.new_page()
            page.goto(url, timeout=15000, wait_until="domcontentloaded")
            text = ""
            for sel in ["[data-automation='jobAdDetails']","[data-automation='jobDescription']","[data-automation='job-detail']","article","main"]:
                try:
                    el = page.query_selector(sel)
                    if el:
                        t = el.inner_text()
                        if t and len(t) > 50: text = t; break
                except Exception: pass
            if not text: text = page.inner_text("body")[:8000]
            print(re.sub(r'\s+',' ',text).strip()[:8000])
        finally:
            browser.close()
except Exception:
    print("")
PYEOF
    )
    desc=$(echo "$desc" | tr -d '\r\n' | head -c "$CIE_RAW_TEXT_MAX")
    if [[ -n "$desc" ]]; then
        CIE_DESC_CACHE["$url"]="$desc"
        CIE_DESC_AT["$url"]="$(date +%s)"
        _desc_fetch_count=$((_desc_fetch_count+1))
        log "Fetched description ($_desc_fetch_count/$CIE_MAX_DESC_FETCHES_PER_RUN): $url"
    else
        log "Empty/failed description (NOT cached): $url"
    fi
    echo "$desc"
}

# -----------------------------------------------------------------------------
# ACQUISITION (H3 — fail when all queries fail; propagate dedup errors)
# -----------------------------------------------------------------------------
_acquire_jobstreet() {
    local output_file="$1"
    > "$output_file"
    _load_desc_cache

    local no_desc_count=0 total_lines=0 successful_queries=0 failed_queries=0

    for query in "${QA_KEYWORDS[@]}"; do
        log "Fetching jobs for keyword: '$query'"
        local raw_output
        #if ! raw_output=$(python3 "$CIE_SCRAPER" "$query" 2>/dev/null); then
        if ! raw_output=$(timeout 300 python3 "$CIE_SCRAPER" "$query" 2>/dev/null); then
            log "WARNING: Scraper failed for '$query'"
            failed_queries=$((failed_queries+1))
            continue
        fi
        successful_queries=$((successful_queries+1))
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            total_lines=$((total_lines+1))
            local id title company url description
            id=$(printf '%s' "$line" | cut -d'|' -f1)
            title=$(printf '%s' "$line" | cut -d'|' -f2)
            company=$(printf '%s' "$line" | cut -d'|' -f3)
            url=$(printf '%s' "$line" | cut -d'|' -f4)
            description=$(printf '%s' "$line" | cut -d'|' -f5-)
            [[ -z "$id" || -z "$title" ]] && continue

            if [[ -z "$description" && "$CIE_FETCH_DESCRIPTIONS" != "false" ]]; then
                description=$(_fetch_description_playwright "$url" 2>/dev/null || echo "")
            fi
            [[ -z "$description" ]] && no_desc_count=$((no_desc_count+1))
            description="${description:0:$CIE_RAW_TEXT_MAX}"

            jq -c -n \
                --arg id "$id" --arg title "$title" --arg company "$company" \
                --arg url "$url" --arg description "$description" \
                '{id:$id, title:$title, company:$company, url:$url, description:$description, salary:null, location:"Philippines"}' \
                >> "$output_file"
        done <<< "$raw_output"
    done

    _save_desc_cache

    if [[ $successful_queries -eq 0 ]]; then
        log "ERROR: All $failed_queries scraper queries failed. Acquisition aborted."
        return 1
    fi
    log "Queries: $successful_queries succeeded, $failed_queries failed."

    if [[ -s "$output_file" ]]; then
        local dedup_tmp
        _mktemp dedup_tmp || return 1
        if ! jq -s '
          group_by(.id)
          | map(reduce .[] as $x ({};
              .id = $x.id
              | .title = (
                  if (($x.title // "") | length) > ((.title // "") | length)
                  then $x.title else (.title // "") end)
              | .company = (
                  if (($x.company // "") | length) > ((.company // "") | length)
                  then $x.company else (.company // "") end)
              | .url = (if ($x.url // "") != "" then $x.url else (.url // "") end)
              | .description = (
                  if ($x.description // "") == "" then (.description // "")
                  elif ((.description // "") | length) < ($x.description | length) then $x.description
                  else (.description // "") end)
              | .salary = ($x.salary // .salary)
              | .location = ($x.location // .location)
            ))
          | .[]
        ' -c "$output_file" > "$dedup_tmp"; then
            log "ERROR: Job deduplication failed (jq error)."
            rm -f "$dedup_tmp"
            return 1
        fi
        if ! mv "$dedup_tmp" "$output_file"; then
            log "ERROR: Could not publish deduplicated job stream."
            rm -f "$dedup_tmp"
            return 1
        fi
    fi

    local total_unique; total_unique=$(wc -l < "$output_file")
    log "Total lines from scraper: $total_lines → unique jobs: $total_unique"
    if (( no_desc_count > 0 )); then
        log "WARNING: $no_desc_count jobs had no description."
    fi
    return 0
}

# -----------------------------------------------------------------------------
# TRANSACTION EXECUTION
# -----------------------------------------------------------------------------
_execute_transaction() {
    local sql_file="$1" job_id="$2"
    local attempt=1
    local error_log
    while [[ $attempt -le $CIE_MAX_RETRIES ]]; do
        _mktemp error_log || return 1
        if sqlite3 "$CIE_DB_PATH" <<EOF 2> "$error_log"
.bail on
.timeout 5000
BEGIN IMMEDIATE;
$(cat "$sql_file")
COMMIT;
EOF
        then
            rm -f "$error_log"; return 0
        else
            local err_msg; err_msg=$(cat "$error_log")
            if echo "$err_msg" | grep -qiE 'database is locked|database schema is locked|SQLITE_BUSY|SQLITE_LOCKED|SQLITE_IOERR_BLOCKED|IOERR_BLOCKED'; then
                log "Transient lock (attempt $attempt/$CIE_MAX_RETRIES) for $job_id"
                rm -f "$error_log"
                if [[ $attempt -lt $CIE_MAX_RETRIES ]]; then
                    local delay=$((1 << (attempt - 1))); ((delay > 30)) && delay=30
                    sleep "$((delay + RANDOM % 3))"
                fi
                ((attempt++)); continue
            else
                log "ERROR: Transaction failed for $job_id (attempt $attempt): $err_msg"
                local failed_sql="${CIE_LOG_DIR}/failed_transaction_${job_id}_$(date +%Y%m%d_%H%M%S).sql"
                cp "$sql_file" "$failed_sql"
                log "Failed SQL saved to $failed_sql"
                rm -f "$error_log"; return 1
            fi
        fi
    done
    log "ERROR: Transaction failed for $job_id after $CIE_MAX_RETRIES attempts."
    return 1
}

# -----------------------------------------------------------------------------
# SQL BUILDERS (H7 — pin subject_type + source_system)
# -----------------------------------------------------------------------------
_append_company_sql() {
    local company="$1" sql_file="$2"
    cat >> "$sql_file" <<EOF
INSERT INTO companies (name, first_seen, last_seen)
VALUES ('$(sql_quote "$company")', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
ON CONFLICT(name) DO UPDATE SET last_seen = CURRENT_TIMESTAMP;
EOF
}

_append_evidence_sql() {
    local company="$1" url="$2" raw_text="$3" sql_file="$4"
    cat >> "$sql_file" <<EOF
INSERT INTO evidence (subject_type, subject_id, source_system, source_type, source_url, raw_text)
SELECT 'company', c.id, 'JobStreet', 'job_description', '$(sql_quote "$url")', '$(sql_quote "$raw_text")'
FROM companies c WHERE c.name = '$(sql_quote "$company")'
ON CONFLICT(subject_type, subject_id, source_url, raw_text) DO NOTHING;
EOF
}

_append_job_sql() {
    local job_id="$1" title="$2" company="$3" url="$4" raw_text="$5" sql_file="$6"
    cat >> "$sql_file" <<EOF
INSERT INTO jobs (id, title, evidence_id, company_id, posted_date, seen_date)
SELECT '$(sql_quote "$job_id")', '$(sql_quote "$title")', e.id, c.id, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
FROM companies c, evidence e
WHERE c.name = '$(sql_quote "$company")'
  AND e.subject_type='company' AND e.subject_id=c.id
  AND e.source_system='JobStreet' AND e.source_type='job_description'
  AND e.source_url='$(sql_quote "$url")'
  AND e.raw_text='$(sql_quote "$raw_text")'
ON CONFLICT(id) DO UPDATE SET
  seen_date = CURRENT_TIMESTAMP,
  title = excluded.title,
  evidence_id = excluded.evidence_id;
EOF
}

_append_classification_results_sql() {
    local company="$1" url="$2" classifier_id="$3" obs_type="$4" concept="$5" raw_text="$6" sql_file="$7"
    local concept_id; concept_id=$(_get_concept_id "$concept")
    cat >> "$sql_file" <<EOF
INSERT INTO observations (evidence_id, classifier_id, observation_type, matched_text)
SELECT e.id, $classifier_id, '$obs_type', '$(sql_quote "$concept")'
FROM companies c, evidence e
WHERE c.name='$(sql_quote "$company")' AND e.subject_type='company' AND e.subject_id=c.id
  AND e.source_system='JobStreet' AND e.source_type='job_description'
  AND e.source_url='$(sql_quote "$url")' AND e.raw_text='$(sql_quote "$raw_text")'
ON CONFLICT(evidence_id, classifier_id, observation_type, matched_text) DO NOTHING;
EOF
    if [[ -n "$concept_id" ]]; then
        cat >> "$sql_file" <<EOF
INSERT INTO resolutions (observation_id, concept_id, resolver_version, taxonomy_version)
SELECT o.id, $concept_id, 'resolver_v1', 'taxonomy_v1'
FROM observations o
JOIN evidence e ON e.id=o.evidence_id
JOIN companies c ON c.id=e.subject_id
WHERE c.name='$(sql_quote "$company")' AND e.source_url='$(sql_quote "$url")'
  AND e.subject_type='company' AND e.source_system='JobStreet' AND e.source_type='job_description'
  AND e.raw_text='$(sql_quote "$raw_text")'
  AND o.classifier_id=$classifier_id AND o.observation_type='$obs_type'
  AND o.matched_text='$(sql_quote "$concept")'
ON CONFLICT(observation_id, concept_id) DO NOTHING;
EOF
    else
        cat >> "$sql_file" <<EOF
INSERT INTO unknown_observations (observation_id, matched_text, reason)
SELECT o.id, '$(sql_quote "$concept")', 'No matching taxonomy concept'
FROM observations o
JOIN evidence e ON e.id=o.evidence_id
JOIN companies c ON c.id=e.subject_id
WHERE c.name='$(sql_quote "$company")' AND e.source_url='$(sql_quote "$url")'
  AND e.subject_type='company' AND e.source_system='JobStreet' AND e.source_type='job_description'
  AND e.raw_text='$(sql_quote "$raw_text")'
  AND o.classifier_id=$classifier_id AND o.observation_type='$obs_type'
  AND o.matched_text='$(sql_quote "$concept")'
ON CONFLICT(observation_id) DO UPDATE SET seen_count = seen_count+1, last_seen = CURRENT_TIMESTAMP;
EOF
    fi
}

_append_job_event_sql() {
    local job_id="$1" company="$2" title="$3" sql_file="$4"
    cat >> "$sql_file" <<EOF
INSERT INTO events (event_type, subject_type, subject_id, payload)
SELECT 'JobObserved', 'job', j.id,
       json_object('payload_version',1,'company','$(sql_quote "$company")','title','$(sql_quote "$title")')
FROM jobs j
WHERE j.id = '$(sql_quote "$job_id")'
  AND NOT EXISTS (SELECT 1 FROM events e2
                  WHERE e2.event_type='JobObserved' AND e2.subject_type='job' AND e2.subject_id=j.id);
EOF
}

# -----------------------------------------------------------------------------
# BUILD JOB SQL (C4 — caller supplies output file, no subshell return)
# -----------------------------------------------------------------------------
_build_job_sql_into() {
    local out_file="$1" job_json="$2"
    > "$out_file"
    local title company url job_id salary location description classifier_id raw_text classes
    local fields
    mapfile -t fields < <(jq -r '
        .title // "", .company // "", .url // "", .id // "",
        (.salary | tostring), .location // "", .description // ""
    ' <<<"$job_json")
    [[ ${#fields[@]} -ne 7 ]] && { log "ERROR: jq extraction returned ${#fields[@]} fields, expected 7."; return 1; }
    title="${fields[0]}"; company="${fields[1]}"; url="${fields[2]}"; job_id="${fields[3]}"
    salary="${fields[4]}"; location="${fields[5]}"; description="${fields[6]}"
    [[ -z "$title" || -z "$company" ]] && return 1

    classifier_id=$(_get_classifier_id "$CIE_CLASSIFIER_NAME" "$CIE_CLASSIFIER_VERSION")
    [[ -z "$classifier_id" ]] && { log "ERROR: Classifier $CIE_CLASSIFIER_NAME/$CIE_CLASSIFIER_VERSION not registered"; return 1; }

    raw_text="$title $company $location $description"
    raw_text="${raw_text:0:$CIE_RAW_TEXT_MAX}"
    classes=$(_classify_text_awk "$raw_text")

    _append_company_sql "$company" "$out_file"
    _append_evidence_sql "$company" "$url" "$raw_text" "$out_file"
    _append_job_sql "$job_id" "$title" "$company" "$url" "$raw_text" "$out_file"
    if [[ -n "$classes" ]]; then
        while IFS='|' read -r obs_type concept; do
            [[ -z "$concept" ]] && continue
            _append_classification_results_sql "$company" "$url" "$classifier_id" "$obs_type" "$concept" "$raw_text" "$out_file"
        done <<< "$classes"
    fi
    _append_job_event_sql "$job_id" "$company" "$title" "$out_file"

    cat >> "$out_file" <<SQLEOF
INSERT OR IGNORE INTO classifier_coverage (evidence_id, classifier_id)
  SELECT e.id, $classifier_id FROM evidence e
  JOIN companies c ON c.id=e.subject_id
  WHERE c.name='$(sql_quote "$company")'
    AND e.subject_type='company' AND e.source_system='JobStreet' AND e.source_type='job_description'
    AND e.source_url='$(sql_quote "$url")' AND e.raw_text='$(sql_quote "$raw_text")';
SQLEOF
    return 0
}

# -----------------------------------------------------------------------------
# PROCESS JOB
# -----------------------------------------------------------------------------
_process_job() {
    local job_json="$1"
    local title; title=$(jq -r '.title // ""' <<<"$job_json")
    if [[ -n "$title" ]] && echo "$title" | grep -qiE "$CIE_EXCLUDE_RE"; then
        return 2
    fi
    local sql_file
    _mktemp sql_file || return 1
    if ! _build_job_sql_into "$sql_file" "$job_json"; then
        log "ERROR: failed to build SQL."
        rm -f "$sql_file"
        return 1
    fi
    local job_id; job_id=$(echo "$job_json" | jq -r '.id // "unknown"')
    if ! _execute_transaction "$sql_file" "$job_id"; then
        log "Failed to commit job $job_id."
        sqlite3 "$CIE_DB_PATH" "INSERT INTO events (event_type, subject_type, subject_id, payload) VALUES ('JobFailed','job','$(sql_quote "$job_id")', json_object('payload_version',1,'error','transaction failed after retries'));" 2>/dev/null || true
        rm -f "$sql_file"; return 1
    fi
    rm -f "$sql_file"; return 0
}

# -----------------------------------------------------------------------------
# QUERY (recent-job evidence only, DISTINCT career concepts, niche-weighted)
# -----------------------------------------------------------------------------
_query_recommendations() {
    local cutoff="$1"
    sqlite3 "$CIE_DB_PATH" <<EOF
WITH recent_jobs AS (
    SELECT id, company_id, evidence_id FROM jobs WHERE seen_date > '$cutoff'
),
job_concepts AS (
    SELECT j.company_id, r.concept_id, t.name AS concept_name,
           COUNT(DISTINCT o.id) AS observation_count,
           COUNT(DISTINCT o.classifier_id) AS classifier_count,
           MAX(e.captured_at) AS last_evidence
    FROM recent_jobs j
    JOIN evidence e ON e.id = j.evidence_id
    JOIN observations o ON o.evidence_id = e.id
    JOIN resolutions r ON r.observation_id = o.id
    JOIN taxonomy t ON t.id = r.concept_id
    GROUP BY j.company_id, r.concept_id
),
career_concepts AS (SELECT DISTINCT concept_id FROM career_knowledge),
weighted AS (
    SELECT jc.company_id,
           (SELECT name FROM companies WHERE id=jc.company_id) AS company_name,
           COUNT(DISTINCT jc.concept_id) AS shared_count,
           SUM(CASE jc.concept_name
                 WHEN 'Hardware-Integration' THEN 5 WHEN 'Firmware' THEN 5
                 WHEN 'Embedded' THEN 4 WHEN 'POS System' THEN 4
                 WHEN 'Printer' THEN 4 WHEN 'AMX Control System' THEN 4
                 WHEN 'Scanner' THEN 3 WHEN 'Payment System' THEN 3
                 WHEN 'AI' THEN 3 WHEN 'Robotics' THEN 3
                 WHEN 'Medical Devices' THEN 3 WHEN 'pytest' THEN 3
                 WHEN 'FinTech' THEN 2 WHEN 'Linux' THEN 2
                 WHEN 'Python' THEN 2 WHEN 'Bash' THEN 2
                 WHEN 'API' THEN 2 WHEN 'Root Cause Analysis' THEN 2
                 WHEN 'Combinatorial Testing' THEN 2 WHEN 'State Transition Testing' THEN 2
                 WHEN 'System Diagnostics' THEN 2
                 WHEN 'Selenium' THEN 1 WHEN 'Cypress' THEN 1
                 WHEN 'Java' THEN 1 WHEN 'QA' THEN 1
                 ELSE 1 END) AS weighted_score,
           MAX(jc.last_evidence) AS most_recent,
           SUM(jc.observation_count) AS total_evidence,
           SUM(jc.classifier_count) AS total_classifiers
    FROM job_concepts jc
    JOIN career_concepts ca ON ca.concept_id = jc.concept_id
    GROUP BY jc.company_id
)
SELECT company_id, company_name, shared_count, weighted_score, most_recent, total_evidence, total_classifiers
FROM weighted
ORDER BY weighted_score DESC, shared_count DESC, most_recent DESC, total_classifiers DESC
LIMIT ${CIE_MAX_RECOMMENDATIONS};
EOF
}

# -----------------------------------------------------------------------------
# NOTIFY (CIE_SEND_EMAIL toggle; corrected classifier-count label)
# -----------------------------------------------------------------------------
_notify_email() {
    local recommendations="$1" cutoff="$2"
    [[ -z "$recommendations" ]] && { log "No recommendations."; return 0; }
    local count; count=$(echo "$recommendations" | wc -l)
    local subject="Career Intelligence: $count companies with new QA roles (niche-weighted)"

    if [[ "$CIE_SEND_EMAIL" == "false" ]]; then
        log "Email suppressed (CIE_SEND_EMAIL=false). Would have sent: $subject"
        return 0
    fi

    local body; _mktemp body || return 1
    {
        printf 'To: %s\n' "$CIE_EMAIL_TO"
        printf 'Subject: %s\n' "$subject"
        printf 'Content-Type: text/plain; charset=UTF-8\n\n'
        printf 'Hi Claive,\n\nCareer Intelligence Engine found %d companies with new QA opportunities.\n\n' "$count"
        printf 'Ranked by weighted concept match (niche-first), recency, and evidence depth.\n\n'
    } >> "$body"

    echo "$recommendations" | while IFS='|' read -r company_id name shared_count weighted_score most_recent evidence classifiers; do
        local encoded_name; encoded_name=$(jq -rn --arg s "$name" '$s|@uri')
        {
            printf '---------------------------------------------------------------------\n'
            printf 'Company: %s\n' "$name"
            printf '   Weighted score: %s   (niche-weighted)\n' "$weighted_score"
            printf '   Shared concepts: %d\n' "$shared_count"
            printf '   Evidence count: %d\n' "$evidence"
            printf '   Last seen: %s\n' "$most_recent"
            printf '   Concept observations: %d\n' "$classifiers"
        } >> "$body"
        sqlite3 -separator '|' "$CIE_DB_PATH" "
            SELECT j.id, j.title, COALESCE(e.source_url,'')
            FROM jobs j LEFT JOIN evidence e ON e.id = j.evidence_id
            WHERE j.company_id = $company_id AND j.seen_date > '$cutoff'
            ORDER BY j.seen_date DESC LIMIT 3;
        " 2>/dev/null | while IFS='|' read -r jid jtitle jurl; do
            [[ -z "$jtitle" ]] && continue
            {
                printf '   • %s\n' "$jtitle"
                [[ -n "$jurl" ]] && printf '     %s\n' "$jurl"
            } >> "$body"
        done
        printf '   Search: https://ph.jobstreet.com/jobs?keywords=%s\n\n' "$encoded_name" >> "$body"
    done

    printf '\n---\nSource: JobStreet Philippines\nApply quickly – positions may close soon.\nGenerated: %s\n' "$(date)" >> "$body"

    if msmtp -a "$CIE_SMTP_ACCOUNT" "$CIE_EMAIL_TO" < "$body"; then
        log "Email sent."
        sqlite3 "$CIE_DB_PATH" "INSERT INTO events (event_type, subject_type, subject_id, payload) VALUES ('RecommendationDelivered','system','0', json_object('payload_version',1,'count',$count));" 2>/dev/null || true
    else
        log "Failed to send email."
        sqlite3 "$CIE_DB_PATH" "INSERT INTO events (event_type, subject_type, subject_id, payload) VALUES ('NotificationFailed','system','0', json_object('payload_version',1,'error','msmtp failed'));" 2>/dev/null || true
    fi
    rm -f "$body"
}

# -----------------------------------------------------------------------------
# MAINTENANCE (WAL busy parse; orphan evidence prune)
# -----------------------------------------------------------------------------
_rotate_logs() {
    find "$CIE_LOG_DIR" -name "cie_*.log" -type f -mtime +"$CIE_LOG_RETENTION_DAYS" -delete 2>/dev/null || true
    find "$CIE_LOG_DIR" -name "cie_search.jsonl" -type f -mtime +"$CIE_LOG_RETENTION_DAYS" -delete 2>/dev/null || true
}

_maintenance() {
    log "Running maintenance..."
    local sql_file; _mktemp sql_file || return 1
    cat > "$sql_file" <<EOF
DELETE FROM jobs WHERE seen_date < datetime('now', '-${CIE_RETENTION_DAYS} days');
DELETE FROM events WHERE timestamp < datetime('now', '-${CIE_RETENTION_DAYS} days');
DELETE FROM evidence
 WHERE subject_type='company' AND source_system='JobStreet'
   AND id NOT IN (SELECT evidence_id FROM jobs)
   AND captured_at < datetime('now', '-7 days');
EOF
    if ! _execute_transaction "$sql_file" "maintenance"; then
        log "ERROR: Maintenance deletion failed; NOT updating last_maintenance."
        rm -f "$sql_file"; return 1
    fi
    rm -f "$sql_file"

    local vac_ok=true ck_ok=true vac_msg="" ck_output="" ck_rc=0
    local db_size; db_size=$(stat -c%s "$CIE_DB_PATH" 2>/dev/null || echo 0)
    if [[ "$db_size" -gt 104857600 ]]; then
        log "VACUUMING database..."
        if ! vac_msg=$(sqlite3 "$CIE_DB_PATH" "VACUUM;" 2>&1); then
            vac_ok=false; log "ERROR: VACUUM failed: $vac_msg"
        fi
    fi
    log "Checkpointing WAL..."
    ck_output=$(sqlite3 "$CIE_DB_PATH" "PRAGMA wal_checkpoint(TRUNCATE);" 2>&1)
    ck_rc=$?
    if [[ $ck_rc -ne 0 ]]; then
        ck_ok=false; log "ERROR: WAL checkpoint CLI failed (rc=$ck_rc): $ck_output"
    else
        local busy
        busy=$(echo "$ck_output" | head -1 | cut -d'|' -f1)
        if [[ "$busy" != "0" ]]; then
            ck_ok=false; log "ERROR: WAL checkpoint blocked (busy=$busy): $ck_output"
        fi
    fi

    local unknowns
    unknowns=$(sqlite3 "$CIE_DB_PATH" "SELECT matched_text, COUNT(*) FROM unknown_observations GROUP BY matched_text ORDER BY COUNT(*) DESC LIMIT 10;" 2>/dev/null)
    if [[ -n "$unknowns" ]]; then
        log "Unknown observations (consider adding to taxonomy):"
        echo "$unknowns" | while IFS='|' read -r text count; do
            log "   '$text' (seen $count times)"
        done
    fi

    sqlite3 "$CIE_DB_PATH" "PRAGMA optimize;" 2>/dev/null || true
    _rotate_logs

    if ! $vac_ok || ! $ck_ok; then
        log "WARNING: VACUUM=$vac_ok CHECKPOINT=$ck_ok — NOT marking maintenance complete."
        return 1
    fi

    sqlite3 "$CIE_DB_PATH" "INSERT OR REPLACE INTO maintenance_state (key, value) VALUES ('last_maintenance', datetime('now'));" 2>/dev/null || {
        log "WARNING: could not write last_maintenance marker."; return 1
    }
    log "Maintenance complete."
    return 0
}

# -----------------------------------------------------------------------------
# MAIN CYCLE
# -----------------------------------------------------------------------------
_main_cycle() {
    log "Starting Career Intelligence Engine v12.10.2"
    _acquire_lock || exit 1
    _db_init
    _desc_fetch_count=0

    local jobstream; _mktemp jobstream || exit 1
    if ! _acquire_jobstreet "$jobstream"; then
        log "ERROR: acquisition failed; skipping processing and recommendation for this cycle."
        rm -f "$jobstream"
        _release_lock
        return 1
    fi

    local job_count=0 excluded_count=0 error_count=0
    while IFS= read -r job_json; do
        [[ -z "$job_json" ]] && continue
        local rc=0
        _process_job "$job_json" || rc=$?
        case "$rc" in
            0) job_count=$((job_count+1)) ;;
            2) excluded_count=$((excluded_count+1)) ;;
            *) error_count=$((error_count+1)) ;;
        esac
    done < "$jobstream"
    rm -f "$jobstream"

    log "Processed: $job_count   Excluded: $excluded_count   Errors: $error_count   Desc fetches: $_desc_fetch_count"

    local cutoff; cutoff=$(date -d "${CIE_CUTOFF_MINUTES} minutes ago" '+%Y-%m-%d %H:%M:%S')
    local recommendations; recommendations=$(_query_recommendations "$cutoff")
    if [[ -n "$recommendations" ]]; then
        _notify_email "$recommendations" "$cutoff"
    else
        log "No new recommendations."
    fi

    local last_maintenance
    last_maintenance=$(sqlite3 "$CIE_DB_PATH" "SELECT value FROM maintenance_state WHERE key='last_maintenance';" 2>/dev/null || echo "")
    local run_maint=false
    if [[ -z "$last_maintenance" ]]; then
        run_maint=true
    else
        local last_epoch; last_epoch=$(date -d "$last_maintenance" +%s 2>/dev/null || echo 0)
        [[ $(( ( $(date +%s) - last_epoch ) / 86400 )) -gt 7 ]] && run_maint=true
    fi
    if $run_maint; then
        _maintenance || log "WARNING: maintenance failed; will retry next cycle."
    fi

    _release_lock
    log "Cycle complete"
}

# -----------------------------------------------------------------------------
# SIGNAL HANDLING
# -----------------------------------------------------------------------------
_cleanup() {
    _release_lock
    _save_desc_cache 2>/dev/null || true
    _cleanup_temp_files
}
trap '_cleanup' EXIT
trap '_cleanup; exit 130' INT
trap '_cleanup; exit 143' TERM

# -----------------------------------------------------------------------------
# ENTRY
# -----------------------------------------------------------------------------
if [[ "${1:-}" == "--once" ]]; then
    _main_cycle
else
    while true; do
        _main_cycle
        sleep $(( (RANDOM % 21) + 55 ))m
    done
fi
