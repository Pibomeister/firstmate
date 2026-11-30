AC5/AC6 ruby dependency (head 6a31110c, base ead545f9)
- Callers: tests/fm-test-run.test.sh (parses .github/workflows/ci.yml), tests/fm-ci-workflow.test.sh (CI workflow YAML contract), tests/fm-nm-test-contract.test.sh (.no-mistakes.yaml). All use `ruby -ryaml` as an independent YAML parser.
- Provisioned without system install: ruby/ruby-builder toolcache ruby-3.4.6-ubuntu-24.04.tar.gz extracted to a /tmp scratch dir, wrapped with LD_LIBRARY_PATH+RUBYLIB, prepended to PATH for the test runs only; removed afterwards.
Results:
- fm-procevent-no-mistakes.test.sh: rc=0 (10 ok)
- fm-nm-test-contract.test.sh: rc=0
- fm-crew-state.test.sh: rc=0
- fm-ready-pr-discovery.test.sh: rc=0
- fm-ci-workflow.test.sh: rc=0 (via fm-test-queue)
- fm-test-run.test.sh: rc=1, sole failure "real repository --check-coverage" (portable serial shard timing guard: fm-afk-preallow 2487700ms, fm-unpushed-reconcile 1043032ms over 780000ms target). `bin/fm-test-run.sh --check-coverage` fails identically on base ead545f9 (git archive extract) -> pre-existing, not caused by this branch; CI hint timing data is unchanged by this branch.
- Branch up to date: origin/main == ead545f9, ancestor of HEAD; no merge needed.
