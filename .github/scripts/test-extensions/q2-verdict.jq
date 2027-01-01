# Decide if an extension works with Quarto 2, from its test results.

import "q2-warning-codes" as $codes;

def minimum_similarity: 0.98;
def media: ["iframe", "video", "audio", "canvas"];

def latest: max_by(.quarto_version | [scan("[0-9]+") | tonumber]);

# The render on the latest Quarto 1 release fails. If the release has no
# result, or skips the extension, the prerelease decides.
def fails_on_quarto_1:
  (map(select(.quarto_channel == "release")) | latest) as $release
  | (if $release == null or $release.status == "skip"
     then map(select(.quarto_channel == "prerelease")) | latest
     else $release end)
  | .status == "fail" and .stage == "render";

def media_count: [.[media[]] // 0] | add;

def is_syntax_code:
  $codes::codes[0] as $rules
  | IN($rules.syntax[])
    or (startswith($rules.syntax_prefix) and (IN($rules.not_syntax[]) | not));

# The comparison has every value that the verdict needs. A value that was not
# valid is absent.
def is_complete:
  .state == "done"
  and .outputs.missing != null
  and .files.missing != null
  and ((.text // {}) | length > 0 and all(.similarity != null))
  and .elements.quarto_1 != null
  and .elements.quarto_2 != null
  and .warnings.new_codes != null
  and .warnings.new_uncoded != null;

# The input is the Quarto 2 result of a pass. The first condition that matches
# wins, so a known difference comes before a value that is absent.
def pass_verdict($contributes):
  .comparison
  | ((.warnings.new_codes // []) - $codes::codes[0].exempt) as $new_codes
  | if . == null then null
    elif any($contributes[]; . == "engine") then
      ["unknown", "Quarto 2 support for engine extensions is not tested yet."]
    elif .state == "no-reference" then ["unknown", "Quarto 1 gives no output to compare with."]
    elif (.outputs.left_out // 0) > 0 then
      ["unknown", "Quarto 2 does not render all the documents of this project."]
    elif (.outputs.missing // 0) > 0 then
      ["not-yet", "Quarto 2 does not make all the output that Quarto 1 makes."]
    elif (.files.missing // 0) > 0 then
      ["not-yet", "Quarto 2 leaves out scripts or styles of this extension."]
    elif any((.text // {})[]; .similarity != null and .similarity < minimum_similarity) then
      ["not-yet", "The text of the output differs from Quarto 1."]
    elif .elements.quarto_2 != null
      and (.elements.quarto_2 | media_count) < (.elements.quarto_1 // {} | media_count) then
      ["not-yet", "Quarto 2 leaves out media of the output."]
    elif (.warnings.new_uncoded // 0) > 0 or any($new_codes[]; is_syntax_code | not) then
      ["not-yet", "Quarto 2 gives warnings."]
    elif $new_codes != [] then
      ["not-yet", "Quarto 2 gives warnings about the syntax of a document."]
    elif is_complete | not then ["unknown", "The output could not be compared."]
    elif any($contributes[]; . == "revealjs-plugin") and (.text | has("revealjs") | not) then
      ["unknown", "No Reveal.js document shows this plugin."]
    else ["compatible", null] end;

# The input is one Quarto 2 result. The output is a state and a reason, or null
# for a pass without a comparison. The first condition that matches wins.
def q2_verdict($contributes; $quarto_1):
  .failure_reason as $why
  | if .status == "pass" then
      pass_verdict($contributes)
    elif .stage == "quarto-version" then
      ["not-yet", "Needs Quarto \($why | ltrimstr("requires Quarto >=")) or later."]
    elif .stage != "render" then ["unknown", "The test could not run."]
    elif $why == "timeout" then ["unknown", "The render with Quarto 2 took too long."]
    elif $why == "nothing-rendered" then ["unknown", "The test found no document to render."]
    elif $why == "engine-unavailable" then
      ["unknown", "The test environment could not run the code in the documents."]
    elif ($quarto_1 | fails_on_quarto_1) then ["unknown", "This extension also fails with Quarto 1."]
    elif $why == "shortcode-error" then ["not-yet", "A shortcode fails with Quarto 2."]
    else ["not-yet", "The render with Quarto 2 failed (\($why))."] end;
