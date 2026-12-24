# Preserve the complete driver response on disk. Print a short working set
# with the selectors needed for the next action. Never summarize secure values.
def short:
  if type == "string" then .[:140] else . end;
def control:
  {id, role: (.role_description // .role), selector: (.automation_id // .identifier),
   label: ((.label // .name // .title) | short),
   value: (if .is_password or .raw.isPassword or .is_secure or
              ((.role_description // .role // "") | test("secure|password";"i"))
           then null else ((.value // .raw.value) | short) end)}
  | with_entries(select(.value != null and .value != ""));
.data as $d |
[$d.ui_elements[] | select((.id // "") | tostring | startswith("menu") | not)
 | control | select(.label or .selector or .value or .id)] as $controls |
{app: ($d.application_name // $d.app // $app), window_title: $d.window_title,
 window_id: ($d.window_id // $d.observation.target.window_id // $d.windows[0].hwnd),
 snapshot_id: $d.snapshot_id, screenshot: ($base + ".png"), accessibility: ($base + ".json"),
 controls: $controls[:32], remaining: ([$controls|length - 32, 0] | max)}
