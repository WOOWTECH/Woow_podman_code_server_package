# shellcheck shell=bash
# scripts/render-args.sh: render values computed from ~/.config/woow-code-server/woow-code-server.env.
# Sourced by scripts/install.sh and tests/dryrun.sh, so CI renders exactly what a host gets.
# render_args <envfile>: QL_ENV is loaded; sets RENDER_ARGS=(KEY=VALUE...).
#
# An env file from before CODE_SERVER_TZ / CODE_SERVER_LOG_LEVEL existed renders what the unit
# always had: TZ=Asia/Taipei (PARITY_CONTRACT §2.3) and info, code-server's own default level.
# tests/fixtures/toypark-test.env is such a file, so the dry-run CI proves an upgrade renders.
render_args() {
  local tz level
  tz=$(ql_env_get CODE_SERVER_TZ Asia/Taipei)
  ql_assert_match CODE_SERVER_TZ "$tz" '[A-Za-z][A-Za-z0-9_+/-]*'
  level=$(ql_env_get CODE_SERVER_LOG_LEVEL info)
  ql_assert_match CODE_SERVER_LOG_LEVEL "$level" 'trace|debug|info|warn|error'
  # shellcheck disable=SC2034 # RENDER_ARGS is read by the caller
  RENDER_ARGS=(CODE_SERVER_TZ="$tz" CODE_SERVER_LOG_LEVEL="$level")
}
