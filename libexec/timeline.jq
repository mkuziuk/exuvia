def md: gsub("(?<c>[\\\\`*_\\[\\]<>#])"; "\\\(.c)");

"# Test action timeline", "",
"Chronological actions and visual checkpoints for run `\($id)`.",
if length == 0 then "", "No actions were recorded."
else
  .[] |
  "", "## \(.sequence). \(.title | md)", "",
  "**\(.timestamp) · \(.status)**", "", (.description | md),
  (if (.screenshot // "") != "" then "", "![\(.title | md)](./\(.screenshot))" else empty end),
  (if (.accessibility // "") != "" then "", "[Accessibility snapshot](./\(.accessibility))" else empty end)
end
