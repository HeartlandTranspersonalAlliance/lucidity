# shellcheck shell=bash
set -euo pipefail
die() { echo "lucidity: $*" >&2; exit 2; }
repo() { cd "$(git rev-parse --show-toplevel)"; [[ -f deployments/production.json ]] || die "Run from the Lucidity repository"; }
toplevel='.#nixosConfigurations.lucidity.config.system.build.toplevel'
case "${1:-help}" in
  check) repo; exec nix flake check --no-write-lock-file ;;
  build) repo; exec nix build "$toplevel" --no-write-lock-file ;;
  vm)
    repo
    case "${2:-}" in
      test) exec nix build -L .#checks.x86_64-linux.platform-vm ;;
      start) vm=$(nix build --no-link --print-out-paths .#nixosConfigurations.lucidity-test.config.system.build.vm)
             exec "$vm/bin/run-lucidity-test-vm" ;;
      load|soak) exec bash scripts/soak.sh "$2" ;;
      *) die "vm test|start|load|soak" ;;
    esac ;;
  diff)
    repo
    target=$(nix build --print-out-paths --no-link "$toplevel")
    exec nix store diff-closures "${2:-/run/current-system}" "$target" ;;
  apps)
    [[ ${2:-} == list ]] || die "apps list"
    if [[ -r /etc/lucidity/apps.json ]]; then
      exec jq . /etc/lucidity/apps.json
    fi
    repo
    exec nix eval --raw '.#nixosConfigurations.lucidity.config.environment.etc."lucidity/apps.json".text' ;;
  logs)
    unit=$(jq -er --arg app "${2:-}" '.[$app].unit' /etc/lucidity/apps.json) || die "Unknown app"
    exec journalctl --unit="$unit" -n 100 -f ;;
  status)
    systemctl --failed --no-pager
    exec lucidity-gitops status ;;
  deploy|rollback)
    repo
    [[ ${2:-} =~ ^[0-9]+$ ]] || die "$1 VALIDATION_RUN_ID [--maintenance]"
    maintenance=false
    if [[ ${3:-} == --maintenance ]]; then maintenance=true; fi
    exec gh workflow run promote.yml --ref main -f "run_id=$2" -f "maintenance=$maintenance" ;;
  backup) shift; exec bash @backup@ "$@" ;;
  infra) repo; shift; exec bash scripts/infra.sh "$@" ;;
  matrix)
    [[ ${2:-} == check ]] || die "matrix check [--baseline]"
    repo
    shift 2
    exec python3 -I scripts/verify_matrix_discovery.py "$@" ;;
  mesh) shift; exec nebula-cert "$@" ;;
  help|--help|-h) echo "lucidity check | build | diff [OLD_SYSTEM] | vm test|start|load|soak | apps list | status | logs APP | deploy|rollback RUN_ID [--maintenance] | backup init|run|snapshots|check|check-full|restore | infra ... | matrix check [--baseline] | mesh ..." ;;
  *) die "Unknown command. Use lucidity help" ;;
esac
