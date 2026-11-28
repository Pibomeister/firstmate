. "$(dirname "$0")/lib.sh"
s=$1; mk $s || exit 9; echo "=== $s  $(date +%T)"
quiet() { sleep "$1"; echo "after ${1}s: results=$(results | wc -l) attaches=$(grep -c 'axi run' $H/nm/calls)"; }
case $s in
 base-repro) export CODE=$D/base; move_head; arm; wait_result 40; report ;;
 head-moved-gate) move_head; arm; quiet 135; { status_toon running pending; printf 'gate:\n  step: review\n'; } > $H/nm/status; wait_result 90; report
    echo '--- pane:'; "$ROOT/bin/fm-lab-home.sh" tmux "$H" capture-pane -p -t lab:fm-ship; echo '--- inbox:'; cat $H/state/ship.inbox/*.msg
    echo "HEAD after: $(git -C $H/workdir log --oneline | head -1)" ;;
 head-recovers) move_head; arm; quiet 20; printf 'outcome: checks-passed\n' > $H/nm/drive; git -C $H/workdir rev-parse HEAD > $H/nm/runhead; wait_result 90; report ;;
 daemon-down) move_head; arm; quiet 20; echo '○ daemon not running' > $H/nm/daemon; wait_result 90; report ;;
 daemon-unanswered) move_head; touch $H/nm/daemon-hang; arm; quiet 125; report ;;
 ci-markers) move_head; status_toon running running > $H/nm/status
    printf 'all CI checks passed - still monitoring until merged or closed\nchecks failed, fixing\n' > $H/nm/ci-log; arm; quiet 75
    printf 'all CI checks passed - still monitoring until merged or closed\nbase branch advanced (abc), re-arming CI monitor timeout\n' >> $H/nm/ci-log; wait_result 90; report ;;
 ci-nochecks) move_head; status_toon running running > $H/nm/status; echo 'repository declares no CI (no_ci: true) - treating as all checks passed - still monitoring until merged or closed' > $H/nm/ci-log; arm; wait_result 40; report ;;
 no-run) touch $H/nm/norun; printf 'current_branch: fm/task\nruns_on_current_branch: 0\n' > $H/nm/status; arm; wait_result 40; sleep 65; report ;;
 other-branch) move_head; status_toon running pending fm/other > $H/nm/status; arm; wait_result 40; report ;;
 detached) move_head; git -C $H/workdir checkout -q --detach; arm; wait_result 40; report ;;
 parked) move_head; { status_toon running pending; printf 'gate:\n  step: review\n'; } > $H/nm/status; arm; wait_result 40; report ;;
 status-fails) move_head; touch $H/nm/status-fail; arm; wait_result 40; report ;;
 elapsed) arm; quiet 3; touch $H/nm/elapse; quiet 4; touch $H/nm/elapse; quiet 4; printf 'outcome: checks-passed\n' > $H/nm/drive; wait_result 40; report ;;
 other-error) printf 'error: wait of daemon lock elapsed while driving the run: io failure\n' > $H/nm/fail; arm; wait_result 40; sleep 5; report ;;
esac
echo "end $(date +%T)"; cleanup
