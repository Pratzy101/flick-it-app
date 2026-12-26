#!/bin/zsh
# Runs the repository-local .NET SDK in .dotnet/sdk (Docs/WINDOWS.md, W1) so nothing leaves this
# folder: telemetry off, first-run and NuGet state kept under .dotnet/, no update checks.
# Projects add their own nuget.config with no package sources, so restores never go online.
#   Tools/dotnet.sh build windows/...      (from the repository root)
set -eu
ROOT=${0:A:h:h}
export DOTNET_ROOT=$ROOT/.dotnet/sdk
export DOTNET_CLI_HOME=$ROOT/.dotnet/home
export NUGET_PACKAGES=$ROOT/.dotnet/nuget
export DOTNET_CLI_TELEMETRY_OPTOUT=1
export DOTNET_NOLOGO=1
export DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
export DOTNET_GENERATE_ASPNET_CERTIFICATE=false
export DOTNET_ADD_GLOBAL_TOOLS_TO_PATH=false
export DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE=1
export MSBUILDDISABLENODEREUSE=1
export DOTNET_CLI_USE_MSBUILD_SERVER=0
[[ -x $DOTNET_ROOT/dotnet ]] || { echo "No SDK in $DOTNET_ROOT (see Docs/WINDOWS.md, W1)."; exit 1; }
exec "$DOTNET_ROOT/dotnet" "$@"
