#!/usr/bin/env bash
# Verify: keep newest + previous kernel, prune oldest, boot newest.
# Read-only. Safe to paste into any shell.

fail=0; warn=0; ok=0
check() {
    local label="$1" status="$2" detail="$3"
    case "$status" in
        ok)   printf '  ✅ %-52s %s\n' "$label" "$detail"; ((ok++)) ;;
        warn) printf '  ⚠️  %-52s %s\n' "$label" "$detail"; ((warn++)) ;;
        fail) printf '  ❌ %-52s %s\n' "$label" "$detail"; ((fail++)) ;;
    esac
}

echo "=== 1. installonly_limit (should be 2) ==="
lines=$(grep -cE '^[[:space:]]*installonly_limit[[:space:]]*=' /etc/dnf/dnf.conf 2>/dev/null || echo 0)
if   [[ "$lines" -eq 0 ]]; then check "in /etc/dnf/dnf.conf" fail "not present"
elif [[ "$lines" -gt 1 ]]; then check "in /etc/dnf/dnf.conf" fail "$lines duplicate lines — last wins, fix needed"
else
    fv=$(grep -E '^[[:space:]]*installonly_limit[[:space:]]*=' /etc/dnf/dnf.conf | head -1 | sed 's/.*=//;s/[[:space:]]//g')
    [[ "$fv" == "2" ]] && check "installonly_limit=2" ok "file=$fv" \
                       || check "installonly_limit=2" fail "file=$fv (expected 2)"
fi
ev=$(dnf config-manager --dump 2>/dev/null | grep -i 'installonly_limit' | head -1 | grep -oE '[0-9]+$')
[[ "$ev" == "2" ]] && check "DNF effective value" ok "$ev" \
                   || check "DNF effective value" fail "${ev:-unreadable} (expected 2)"
drops=$(grep -rlE '^[[:space:]]*installonly_limit' /etc/dnf/dnf.conf.d/ 2>/dev/null)
[[ -z "$drops" ]] && check "No drop-in override" ok "none" \
                  || check "No drop-in override" warn "found in: $drops"
excl=$(grep -E '^[[:space:]]*(exclude|excludepkgs)[[:space:]]*=' /etc/dnf/dnf.conf 2>/dev/null | grep -i kernel)
[[ -z "$excl" ]] && check "No kernel exclude" ok "none" \
                 || check "No kernel exclude" fail "$excl"

echo
echo "=== 2. GRUB auto-advance ==="
upd=$(grep -E '^UPDATEDEFAULT' /etc/sysconfig/kernel 2>/dev/null | sed 's/.*=//;s/[[:space:]]//g')
[[ "$upd" == "yes" ]] && check "UPDATEDEFAULT=yes" ok "" \
                      || check "UPDATEDEFAULT=yes" fail "${upd:-unset}"

echo
echo "=== 3. Selector disabled ==="
for u in set-cachyosbore-kernel.path set-cachyosbore-kernel.service; do
    en=$(systemctl is-enabled "$u" 2>/dev/null || echo "not-found")
    ac=$(systemctl is-active  "$u" 2>/dev/null || echo "not-found")
    if [[ "$en" == "not-found" ]]; then
        check "$u" ok "not installed"
    elif [[ "$en" == "enabled" || "$ac" == "active" ]]; then
        check "$u" fail "enabled=$en active=$ac"
    else
        check "$u" ok "enabled=$en active=$ac"
    fi
done

echo
echo "=== 4. Installed kernels ==="
kern=$(rpm -qa 'kernel-cachyos-core*' 2>/dev/null | sed 's/^kernel-cachyos-core-//' | sort -V)
cnt=$(echo "$kern" | grep -c . || echo 0)
echo "  Installed (ascending):"
echo "$kern" | sed 's/^/    /'
newest=$(echo "$kern" | tail -1)
prev=$(echo "$kern" | tail -2 | head -1)
oldest=$(echo "$kern" | head -1)
case "$cnt" in
    0) check "kernel count" fail "none installed" ;;
    1) check "kernel count" warn "1 (no rollback slot)" ;;
    2) check "kernel count" ok "2 — newest + previous" ;;
    *) check "kernel count" warn "$cnt (transient — prunes to 2 on next install)" ;;
esac
echo "  Newest:   ${newest:-<none>}"
echo "  Previous: ${prev:-<none>}"

echo
echo "=== 5. GRUB default ==="
def=$(grubby --default-kernel 2>/dev/null | sed 's|^/boot/vmlinuz-||')
if   [[ -z "$def" ]];            then check "readable" fail "grubby failed"
elif [[ "$def" == "$newest" ]];  then check "= newest installed" ok "$def"
else                                  check "= newest installed" fail "default=$def newest=$newest"
fi

echo
echo "=== 6. Running kernel ==="
run=$(uname -r)
echo "  Running: $run"
if   [[ "$run" == "$newest" ]]; then check "on newest" ok ""
elif [[ "$run" == "$prev"   ]]; then check "on newest" warn "on previous — reboot to advance"
elif echo "$kern" | grep -qx "$run"; then check "on newest" warn "on older kernel — reboot to advance"
else                                     check "on newest" fail "running=$run not in installed list"
fi

echo
echo "=== 7. BLS entries == RPMs ==="
bc=$(ls /boot/vmlinuz-*-cachyos* 2>/dev/null | wc -l)
rc=$(echo "$kern" | grep -c . || echo 0)
[[ "$bc" -eq "$rc" ]] && check "/boot == RPM count" ok "/boot=$bc rpm=$rc" \
                      || check "/boot == RPM count" warn "/boot=$bc rpm=$rc (stale BLS or mid-install)"

echo
echo "=== 8. Versionlock ==="
vl=$(dnf versionlock list 2>/dev/null | grep -c 'kernel' || echo 0)
[[ "$vl" -eq 0 ]] && check "no versionlocked kernels" ok "" \
                  || check "no versionlocked kernels" warn "$vl locked"

echo
echo "=== 9. Prediction: what the next install will do ==="
if [[ "$run" == "$oldest" ]]; then
    next_prune=$(echo "$kern" | head -2 | tail -1)
    note="(running is oldest → protected; second-oldest pruned)"
else
    next_prune=$(echo "$kern" | head -1)
    note="(oldest pruned; running protected if applicable)"
fi
echo "  Next kernel install:"
echo "    - Installs: newest+1"
echo "    - Prunes:   ${next_prune:-<none>} $note"
echo "    - Result:   [${newest:+$newest, }newest+1] (or running + newest+1 if not rebooted)"

echo
echo "=== SUMMARY ==="
printf '  ✅ ok:   %d\n  ⚠️  warn: %d\n  ❌ fail: %d\n\n' "$ok" "$warn" "$fail"
if [[ "$fail" -gt 0 ]]; then
    echo "  → At least one FAIL — policy is not as intended. Fix items marked ❌."
    exit 1
elif [[ "$warn" -gt 0 ]]; then
    echo "  → No failures. Warnings are transient (reboot pending, mid-install, or extra kernel)."
    exit 0
else
    echo "  → All checks passed. Policy: newest + previous kept; GRUB boots newest."
    exit 0
fi
