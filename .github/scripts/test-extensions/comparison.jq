# Check a comparison of the outputs of Quarto 2 with the outputs of Quarto 1.
#
# A container prints the comparison, so a repository can put anything there.
# Only known fields with a number in range, a fixed word, a version or a code
# get through. A bad part is removed, and the rest is kept.

# Give an object with only the field $name, or an empty object when the field is
# absent or when the filter gives no value for it.
def field($name; filter):
  if has($name) then [.[$name] | filter] | if length > 0 then {($name): .[0]} else {} end
  else {} end;

def count: numbers | select(. >= 0 and . <= 1000000 and . == floor) | floor;

# The addition drops the digits that a double cannot hold.
def similarity: numbers | select(. >= 0 and . <= 1) | . + 0;

def version: strings | select(length <= 20 and test("\\A[0-9]+\\.[0-9]+\\.[0-9]+\\z"));

def codes:
  arrays | [.[] | strings | select(length <= 20 and test("\\AQ-[0-9]+-[0-9]+\\z"))] | .[:50];

def expected_and_missing: objects | field("expected"; count) + field("missing"; count);

def families:
  objects
  | with_entries(select(.key | IN("html", "revealjs", "pdf", "docx", "pptx", "text"))
    | select(.value | type == "object")
    | .value |= field("similarity"; similarity) + field("words"; count) + field("different"; count));

def elements:
  objects
  | with_entries(select(.key | IN("img", "svg", "iframe", "video", "audio", "i", "canvas", "object", "embed"))
    | .value = [.value | count][]);

def warnings:
  objects
  | field("codes"; codes) + field("uncoded"; count)
    + field("new_codes"; codes) + field("new_uncoded"; count);

# Input: any JSON value. Output: a comparison with only valid parts.
def checked_comparison:
  if type != "object" or (.state | IN("done", "no-reference", "not-comparable") | not)
  then {state: "not-comparable"}
  else
    {state} + field("quarto_1_version"; version)
    + if .state == "no-reference" then {}
      else
        field("outputs"; objects | expected_and_missing + field("left_out"; count))
        + field("files"; expected_and_missing)
        + field("text"; families)
        + field("elements"; objects | field("quarto_1"; elements) + field("quarto_2"; elements))
        + field("warnings"; warnings)
      end
  end;
