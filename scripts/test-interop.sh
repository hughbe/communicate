#!/bin/sh
# Builds the .NET sample and runs the Swift tests that talk to it, checking that the Swift
# package and the .NET library speak the same protocol. Needs the .NET 11 SDK or later.
set -eu
cd "$(dirname "$0")/.."
dotnet build dotnet/samples/CommunicateChat --configuration Release --nologo --verbosity quiet
COMMUNICATE_DOTNET_CHAT="$PWD/dotnet/samples/CommunicateChat/bin/Release/net11.0/communicate-chat.dll" \
    swift test --filter DotNetInteropTests
