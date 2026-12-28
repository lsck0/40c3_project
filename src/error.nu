# Full text of a caught error: nushell keeps the exit code or the path outside of `msg`.
export def describe-error [err: record]: nothing -> string {
  let details = $err.details? | default {};
  let labels = $details.labels? | default [] | each { $in.text? };
  return ([$err.msg ...$labels $details.help?] | compact --empty | uniq | str join ": ");
}
