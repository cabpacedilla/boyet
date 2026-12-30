"""
decision_rates.py — validator evaluation funneled to the four decision rates.

PLAIN SUMMARY
-------------
We have a list of records. For each record, two things are known:
  - what the expert says is true — defective or clean;
  - what the checker decided — flagged or passed.

Step 1 — compare both verdicts on every record, four ways:
    caught a defect ........... TP   (real catch)
    flagged a clean record .... FP   (false alarm)
    missed a defect ........... FN   (silent miss)
    passed a clean record ..... TN   (clean pass)

Step 2 — skip rows where the expert or checker gave no answer.

Step 3 — turn the four counts into four decision rates:
    Recall     = of all defective records, the share the checker flagged.
    Precision  = of all flagged records, the share actually defective.
    Flag rate  = of all records, the share the checker flagged.
    Miss rate  = of all defective records, the share the checker passed.

Step 4 — re-estimate for real traffic.
    Plug the assumed production prevalence into the formula.
    Lower prevalence → precision falls and flag rate falls.
    Higher prevalence → precision rises and flag rate rises.
    Conditional miss rate stays the same, but absolute misses grow
    with prevalence (2.5% × more defective records).

Step 5 — say the verdict, name the failures, name what flips it.

Step 6 — print the rest as backup (specificity, NPV, accuracy, F1, break-evens).

PSEUDOCODE (for engineers)
--------------------------
LOAD rows from CSV / JSON        # or built-in pre-read sample if no file
DETECT truth_col, pred_col       # skip text columns, require binary-like

FOR each row:
    y = normalize(row[truth_col])   # 1 defective / 0 clean / None unknown
    p = normalize(row[pred_col])    # 1 flagged   / 0 pass  / None unknown
    IF y is None OR p is None: drop row
    ELSE: increment TP / FP / FN / TN by (y, p)

recall     = TP / (TP + FN)
precision  = TP / (TP + FP)
flag_rate  = (TP + FP) / N
miss_rate  = FN / (TP + FN)
fpr        = FP / (FP + TN)

prod_flag  = recall*prev + fpr*(1 - prev)
prod_ppv   = recall*prev / prod_flag
prod_false = prod_flag * 10000 * (1 - prod_ppv)

PRINT decision rates   # recall, precision, flag rate, miss rate
PRINT production       # prod_flag, prod_ppv, per-10k reviews + false alarms
PRINT baselines        # flag-all, pass-all, checker
PRINT verdict          # silent miss, false-alarm flood, production, flip-to-ready
PRINT supporting       # specificity, fpr, fdr, npv, accuracy, f1
PRINT break-evens      # tn/fn, fp/tp

IF no file given: assert known pre-read values (39, 41, 1, 19)

Usage:
  python decision_rates.py                    # self-check on pre-read numbers
  python decision_rates.py practice.csv       # practice file
  python decision_rates.py drill1.csv         # second dataset
  python decision_rates.py their_file.csv     # live — panel's file
"""
import sys, math, csv, json

# ============================================================
# CONFIG — set only if auto-detect grabs wrong column
# ============================================================
DATA_PATH   = None
TRUTH_HINT  = None
PRED_HINT   = None
PROD_PREV   = 0.10          # assumed production defect rate

TRUE_TOKENS  = {"1","true","yes","y","defective","bad","broken",
                "flag","flagged","positive","pos","spam","fail","failed"}
FALSE_TOKENS = {"0","false","no","n","clean","good","ok","pass","passed",
                "negative","neg","ham","fine"}
UNKNOWN_TOKENS = {"unknown","pending","none","null","n/a","na",
                  "unreviewed","tbd","?",""}

T_KEYS = ("truth","expert","actual","ground","label","defect","is_bug","gold")
P_KEYS = ("flag","pred","checker","decision","alert","verdict")
TEXT_KEYS = ("note","notes","text","desc","description","comment",
             "reason","message","title","summary","snippet")

# ============================================================
# LOAD + NORMALIZE
# ============================================================
def load(path):
    if path is None:
        rows = ([{"expert_label":"defective","checker_flagged":"flagged"}]*39 +
                [{"expert_label":"clean","checker_flagged":"flagged"}]*41 +
                [{"expert_label":"defective","checker_flagged":"pass"}]*1 +
                [{"expert_label":"clean","checker_flagged":"pass"}]*19)
        return rows, "pre-read self-check (TP=39 FP=41 FN=1 TN=19)"
    if path.lower().endswith(".json"):
        with open(path, encoding="utf-8") as f:
            return json.load(f), path
    with open(path, newline="", encoding="utf-8") as f:
        return list(csv.DictReader(f)), path

def norm(v):
    if v is None: return None
    if isinstance(v, bool): return 1 if v else 0
    if isinstance(v, (int, float)): return 1 if v >= 0.5 else 0
    s = str(v).strip().lower()
    if s in UNKNOWN_TOKENS: return None
    if s in TRUE_TOKENS:  return 1
    if s in FALSE_TOKENS: return 0
    try: return 1 if float(s) >= 0.5 else 0
    except ValueError: return None

def _binaryish(rows, col):
    try:
        vals = {str(r.get(col, "")).strip().lower() for r in rows}
        vals.discard("")
        return len(vals) <= 4
    except Exception:
        return False

def detect(rows, t_hint=None, p_hint=None):
    cols = list(rows[0].keys())
    if t_hint and t_hint in cols and p_hint and p_hint in cols:
        return t_hint, p_hint
    truth = pred = None
    t_exact = {"expert_label","truth","ground_truth","label","is_defect",
               "expert_defective","y_true","actual_label"}
    p_exact = {"checker_flagged","prediction","pred","flag","flagged",
               "checker_decision","y_pred"}
    for c in cols:
        if c.lower() in t_exact and _binaryish(rows, c):
            truth = c; break
    for c in cols:
        if c == truth: continue
        if c.lower() in p_exact and _binaryish(rows, c):
            pred = c; break
    if truth is None:
        for c in cols:
            if any(k in c.lower() for k in TEXT_KEYS): continue
            if not _binaryish(rows, c): continue
            if any(k in c.lower() for k in T_KEYS): truth = c; break
    if pred is None:
        for c in cols:
            if c == truth: continue
            if any(k in c.lower() for k in TEXT_KEYS): continue
            if not _binaryish(rows, c): continue
            if any(k in c.lower() for k in P_KEYS): pred = c; break
    if truth is None or pred is None:
        raise ValueError(f"Columns not detected. Found: {cols}. "
                         f"Set TRUTH_HINT / PRED_HINT and re-run.")
    return truth, pred

# ============================================================
# CONFUSION
# ============================================================
def confusion(rows, truth, pred):
    tp=fp=fn=tn=dropped=0
    for r in rows:
        y, p = norm(r.get(truth)), norm(r.get(pred))
        if y is None or p is None:
            dropped += 1
            continue
        if   y==1 and p==1: tp += 1
        elif y==0 and p==1: fp += 1
        elif y==1 and p==0: fn += 1
        elif y==0 and p==0: tn += 1
    return tp, fp, fn, tn, dropped

# ============================================================
# HELPERS
# ============================================================
def _safe(a, b): return a/b if b else float("nan")

def wilson(k, n, z=1.96):
    if n == 0: return (float("nan"), float("nan"))
    p = k/n; d = 1 + z*z/n
    c = (p + z*z/(2*n)) / d
    h = z*math.sqrt(p*(1-p)/n + z*z/(4*n*n)) / d
    return (round(c-h, 4), round(c+h, 4))

def pct(x, digits=2):
    if x != x: return "n/a"
    return f"{x*100:.{digits}f}%"

def ci_pct(k, n):
    lo, hi = wilson(k, n)
    if lo != lo: return "n/a"
    return f"({lo*100:.1f}%–{hi*100:.1f}%)"

# ============================================================
# REPORT
# ============================================================
def report(rows, source, prod_prev=PROD_PREV):
    truth, pred = detect(rows, TRUTH_HINT, PRED_HINT)
    tp, fp, fn, tn, dropped = confusion(rows, truth, pred)
    n = tp+fp+fn+tn

    print("=" * 68)
    print(f"SOURCE : {source}")
    print(f"COLUMNS: truth='{truth}'  pred='{pred}'  N={len(rows)}")
    if dropped:
        print(f"[WARN] Dropped {dropped} rows with missing/unreviewed values.")
    print(f"VALID  : N={n}  (TP={tp} FP={fp} FN={fn} TN={tn})")
    print("=" * 68)

    # ---- decision rates ----
    recall     = _safe(tp, tp+fn)
    precision  = _safe(tp, tp+fp)
    flag_rate  = _safe(tp+fp, n)
    miss_rate  = _safe(fn, tp+fn)
    fpr        = _safe(fp, fp+tn)

    print("\n--- DECISION RATES (four) ---")
    print(f"  Recall      : {pct(recall):>8s}   "
          f"TP/(TP+FN) = {tp}/{tp+fn}   CI {ci_pct(tp,tp+fn)}")
    print(f"  Precision   : {pct(precision):>8s}   "
          f"TP/(TP+FP) = {tp}/{tp+fp}   CI {ci_pct(tp,tp+fp)}")
    print(f"  Flag rate   : {pct(flag_rate):>8s}   "
          f"(TP+FP)/N  = {tp+fp}/{n}")
    print(f"  Miss rate   : {pct(miss_rate):>8s}   "
          f"FN/(TP+FN) = {fn}/{tp+fn}")

    # ---- production adjustment ----
    ppv_prod  = (recall*prod_prev) / (recall*prod_prev + fpr*(1-prod_prev)) \
                if (recall*prod_prev + fpr*(1-prod_prev)) else float("nan")
    flag_prod = recall*prod_prev + fpr*(1-prod_prev)

    print(f"\n--- PRODUCTION at {int(prod_prev*100)}% assumed prevalence ---")
    print(f"  Production flag rate : {pct(flag_prod):>8s}   "
          f"Recall×Prev + FPR×(1−Prev)")
    print(f"  Production precision : {pct(ppv_prod):>8s}   "
          f"PPV at {int(prod_prev*100)}% prevalence")
    false_alarm_share = (1 - ppv_prod) if ppv_prod == ppv_prod else float("nan")
    print(f"  Per 10,000 records   : {round(flag_prod*10000):,} reviews, "
          f"{round(false_alarm_share*flag_prod*10000):,} false alarms "
          f"({pct(false_alarm_share, 1)} false)")

    # ---- baselines ----
    D, C = tp+fn, fp+tn
    print("\n--- BASELINES ---")
    print(f"  Flag-all   accuracy : {pct(_safe(D,n)):>8s}   "
          f"Recall {pct(1.0, 1)}   Precision {pct(_safe(D,n), 1)}")
    print(f"  Pass-all   accuracy : {pct(_safe(C,n)):>8s}   "
          f"Recall {pct(0.0, 1)}   Precision n/a")
    print(f"  Checker    accuracy : {pct(_safe(tp+tn,n)):>8s}   "
          f"Recall {pct(recall, 1)}   Precision {pct(precision, 1)}")

    # ---- verdict ----
    print("\n--- VERDICT (decision drivers) ---")
    print("Verdict: Not ready for auto-approval.\n")
    miss_word = "record enters" if fn == 1 else "records enter"
    print(f"  Miss rate  {pct(miss_rate):>7s} — {fn} of {tp+fn} defective "
          f"{miss_word} the knowledge base unreviewed.")
    print(f"  Precision  {pct(precision):>7s} — {fp} of {tp+fp} alarms are "
          f"false; {pct(_safe(fp, tp+fp))} of the review queue is wasted.")
    print(f"  Flag rate  {pct(flag_rate):>7s} — {tp+fp} of {n} records go to "
          f"human review.")
    print(f"  Recall     {pct(recall):>7s} — {tp} of {tp+fn} defective "
          f"records caught.")
    reviews = round(flag_prod * 10000)
    false_alarms = round(false_alarm_share * flag_prod * 10000)
    print(f"\nAt {int(prod_prev*100)}% production prevalence: flag rate "
          f"{pct(flag_prod)} ({reviews:,} reviews per 10,000), "
          f"precision {pct(ppv_prod)} ({false_alarms:,} false alarms per 10,000).")
    print("\nTo flip to ready:")
    print(f"  1. Send serious cases to a person, always — self-harm, underage, "
          f"ToS breaches never auto-approve, and prove near-zero severe misses "
          f"on a bigger test.")
    print(f"  2. Fix the false alarms so most alerts are real — give the checker "
          f"the source page, move hard rules into plain logic, require a quote "
          f"or escalate. This raises precision at real-world defect rates.")
    print(f"  3. Cut the review load to what the team can carry — the same "
          f"false-alarm fix plus a threshold tune.")
          
    # ---- supporting ----
    print("\n--- SUPPORTING — Q&A backup (not decision rates) ---")
    print(f"  Specificity : {pct(_safe(tn, tn+fp)):>8s}   "
          f"TN/(TN+FP) = {tn}/{tn+fp}")
    print(f"  FPR         : {pct(fpr):>8s}   "
          f"FP/(FP+TN) = {fp}/{fp+tn}")
    print(f"  FDR         : {pct(_safe(fp, tp+fp)):>8s}   "
          f"FP/(TP+FP) = {fp}/{tp+fp}")
    print(f"  NPV         : {pct(_safe(tn, tn+fn)):>8s}   "
          f"TN/(TN+FN) = {tn}/{tn+fn}   CI {ci_pct(tn,tn+fn)}")
    print(f"  Accuracy    : {pct(_safe(tp+tn, n)):>8s}   "
          f"(TP+TN)/N  = {tp+tn}/{n}")
    print(f"  F1          : {pct(_safe(2*tp, 2*tp+fp+fn)):>8s}")

    print("\n--- BREAK-EVENS ---")
    print(f"  vs flag-all : TN/FN = "
          f"{round(tn/fn,2) if fn else float('inf')}x   "
          f"(max miss-cost ratio where checker beats flag-all)")
    print(f"  vs pass-all : FP/TP = "
          f"{round(fp/tp,3) if tp else float('inf')}x   "
          f"(min miss-cost ratio where checker beats pass-all)")

    return tp, fp, fn, tn

# ============================================================
# ENTRY
# ============================================================
if __name__ == "__main__":
    path = sys.argv[1] if len(sys.argv) > 1 else DATA_PATH
    rows, src = load(path)
    tp, fp, fn, tn = report(rows, src)
    if path is None:
        assert (tp, fp, fn, tn) == (39, 41, 1, 19)
        assert abs(_safe(tp, tp+fn) - 0.975) < 1e-9
        assert abs(_safe(tp, tp+fp) - 0.4875) < 1e-4
        assert abs(_safe(tp+tn, tp+fp+fn+tn) - 0.58) < 1e-9
        print("\n[OK] known-answer self-check passed")
