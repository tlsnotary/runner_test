#!/bin/bash
# Cancel all in-progress and queued workflows

echo "Canceling all running/queued workflows..."
gh run list --limit 50 | grep -E "in_progress|queued" | awk '{print $6}' | while read id; do
  if [[ "$id" =~ ^[0-9]+$ ]]; then
    echo "  Canceling run $id..."
    gh run cancel "$id" 2>&1 | grep -v "^$" | head -1
  fi
done

echo "✅ All workflows canceled"
gh run list --limit 3
