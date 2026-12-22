#!/bin/bash
# Puts the download page and the latest Thunk.zip online with Vercel.
#
#   ./deploy.sh
#
# The first run may ask you to log in to Vercel in your browser, then creates a project
# called "getthunk", so the site lands at getthunk.vercel.app if that name is free.
set -euo pipefail
cd "$(dirname "$0")/site"

PROJECT="getthunk"

if [ ! -f Thunk.zip ]; then
  echo "There's no Thunk.zip yet. Run ./build.sh first."
  exit 1
fi
if ! command -v npx >/dev/null 2>&1; then
  echo "This needs Node.js for the Vercel command line tool. Get it at https://nodejs.org, then run this again."
  exit 1
fi

VERCEL="npx --yes vercel@latest"

if ! $VERCEL whoami; then
  echo
  echo "Log in to Vercel in the browser window that opens."
  $VERCEL login
fi
if [ ! -f .vercel/project.json ]; then
  $VERCEL project add "$PROJECT" || true
  $VERCEL link --yes --project "$PROJECT"
fi
$VERCEL deploy --prod --yes
