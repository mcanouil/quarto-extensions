"""Compare the outputs of Quarto 2 with the outputs of Quarto 1.

Usage: python3 -I - <quarto 2 workdir> <quarto 1 workdir> <render directory> \
    < compare-outputs.py

The render directory is relative to a workdir.

Stdout is one JSON line with the comparison, without any text of the outputs.
Stderr is a report for people. Everything below the two directories can come
from the repository under test, so nothing there is trusted.
"""

import base64
import itertools
import json
import os
import re
import stat
import subprocess
import sys
from collections import Counter
from difflib import SequenceMatcher
from fnmatch import fnmatchcase
from html.parser import HTMLParser
from urllib.parse import unquote, unquote_to_bytes, urlsplit

import yaml

OUTPUT_LIMIT = 50 * 1024 * 1024
DIAGNOSTICS_LIMIT = 10 * 1024 * 1024
CODES_LIMIT = 50
ORDERED_WORDS_LIMIT = 20_000
TOOL_TIMEOUT = 60
MINIMUM_MESSAGE = 12
SIMILARITY_SCALE = 10_000
UNLISTED_DIRECTORIES = frozenset((".git", ".venv", "node_modules"))
REPORTED_DIFFERENCES = 5
REPORTED_CHARACTERS = 200

PROJECT_FILES = ("_quarto.yml", "_quarto.yaml")
COMPILER_TITLES = frozenset(("LaTeX warning", "typst compile diagnostic"))
PANDOC_MARK = "[WARNING]"

FAMILIES = {
    ".html": "html",
    ".pdf": "pdf",
    ".docx": "docx",
    ".odt": "docx",
    ".epub": "docx",
    ".pptx": "pptx",
    ".md": "text",
    ".tex": "text",
    ".typ": "text",
    ".txt": "text",
    ".adoc": "text",
    ".rst": "text",
    ".ipynb": "text",
    ".xml": "text",
}
COUNTED_ELEMENTS = frozenset(
    ("img", "svg", "iframe", "video", "audio", "i", "canvas", "object", "embed")
)
SKIPPED_ELEMENTS = frozenset(("script", "style", "template", "noscript"))
INLINE_ELEMENTS = frozenset(
    (
        "a",
        "abbr",
        "b",
        "bdi",
        "bdo",
        "cite",
        "code",
        "data",
        "del",
        "dfn",
        "em",
        "font",
        "i",
        "ins",
        "kbd",
        "label",
        "mark",
        "q",
        "s",
        "samp",
        "small",
        "span",
        "strong",
        "sub",
        "sup",
        "time",
        "tt",
        "u",
        "var",
        "wbr",
    )
)


class NotComparable(Exception):
    """The comparison cannot finish."""


class ToolError(Exception):
    """A tool cannot read one output."""


def report(line):
    print(re.sub(r"[\x00-\x1f\x7f-\x9f]+", " ", line), file=sys.stderr)


def is_inside(root, path):
    real_root = os.path.realpath(root)
    return os.path.commonpath([real_root, os.path.realpath(path)]) == real_root


def read_file(root, relative, limit=OUTPUT_LIMIT):
    """Return the content of a regular file of a tree, or None without one."""
    path = os.path.join(root, relative)
    try:
        if not is_inside(root, os.path.dirname(path)):
            return None
        # O_NONBLOCK: the open call of a pipe waits for a writer without it.
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except (OSError, ValueError):
        return None
    with os.fdopen(descriptor, "rb") as file:
        status = os.fstat(descriptor)
        if not stat.S_ISREG(status.st_mode):
            return None
        if status.st_size > limit:
            raise NotComparable(f"{relative} is larger than {limit} bytes")
        return file.read(limit)


def list_files(root, relative):
    """Return the regular files below a directory, relative to it."""
    top = os.path.join(root, relative)
    if not is_inside(root, top):
        return []
    found = []
    for directory, subdirectories, names in os.walk(top):
        subdirectories[:] = [
            name for name in subdirectories if name not in UNLISTED_DIRECTORIES
        ]
        for name in names:
            path = os.path.join(directory, name)
            if stat.S_ISREG(os.lstat(path).st_mode):
                found.append(os.path.relpath(path, top))
    return found


def decode(content):
    return content.decode("utf-8", errors="replace")


def join_white_space(text):
    return " ".join(text.split())


class Scope:
    """The text and the elements of one part of a page."""

    def __init__(self):
        self.tag = None
        self.depth = 0
        self.text = []
        self.elements = Counter()


class Page(HTMLParser):
    """The visible content of a page, and the scripts and styles it loads."""

    def __init__(self, content):
        super().__init__(convert_charrefs=True)
        self.scopes = {name: Scope() for name in ("slides", "main", "body", "page")}
        self.scopes["page"].depth = 1
        self.has_reveal = False
        self.skipped = Counter()
        self.in_head = False
        self.links = []
        self.blocks = []
        self.block = None
        self.feed(decode(content))
        self.close()

    def open_scopes(self):
        if self.in_head or any(self.skipped.values()):
            return []
        return [scope for scope in self.scopes.values() if scope.depth]

    def handle_starttag(self, tag, attrs):
        attributes = {name: value or "" for name, value in reversed(attrs)}
        classes = attributes.get("class", "").split()
        if "reveal" in classes:
            self.has_reveal = True
        for name, scope in self.scopes.items():
            if scope.depth:
                scope.depth += tag == scope.tag
            elif tag == name or (name in classes and name == "slides"):
                scope.tag, scope.depth = tag, 1
        if tag in ("head", "body"):
            self.in_head = tag == "head"
        for scope in self.open_scopes():
            if tag in COUNTED_ELEMENTS:
                scope.elements[tag] += 1
            if tag not in INLINE_ELEMENTS:
                scope.text.append(" ")
        if tag in SKIPPED_ELEMENTS:
            self.skipped[tag] += 1
        if tag in ("script", "style"):
            self.block = []
        if tag == "script" and attributes.get("src"):
            self.links.append(attributes["src"])
        rel = attributes.get("rel", "").lower().split()
        if tag == "link" and "stylesheet" in rel and attributes.get("href"):
            self.links.append(attributes["href"])

    def handle_endtag(self, tag):
        if self.skipped[tag]:
            self.skipped[tag] -= 1
        if tag in ("script", "style") and self.block is not None:
            self.blocks.append("".join(self.block))
            self.block = None
        if tag == "head":
            self.in_head = False
        for scope in self.open_scopes():
            if tag not in INLINE_ELEMENTS:
                scope.text.append(" ")
        for scope in self.scopes.values():
            if scope.depth and tag == scope.tag:
                scope.depth -= 1

    def handle_data(self, data):
        if self.block is not None:
            self.block.append(data)
        for scope in self.open_scopes():
            scope.text.append(data)

    def visible(self, family):
        names = ("main", "body")
        if family == "revealjs":
            names = ("slides", *names)
        return next(
            (self.scopes[name] for name in names if self.scopes[name].tag),
            self.scopes["page"],
        )


def decode_data_uri(uri):
    header, _, data = uri.partition(",")
    content = unquote_to_bytes(data)
    if header.lower().endswith(";base64"):
        try:
            return base64.b64decode(content)
        except ValueError:
            return None
    return content


def read_link(tree, render, output, link):
    """Return the content of a file that a page loads, or None."""
    if link[:5].lower() == "data:":
        return decode_data_uri(link)
    try:
        parts = urlsplit(link)
    except ValueError:
        return None
    if parts.scheme or parts.netloc or not parts.path or parts.path.startswith("/"):
        return None
    relative = os.path.normpath(
        os.path.join(os.path.dirname(output), unquote(parts.path))
    )
    if relative.split("/")[0] == "..":
        return None
    directories = [f"outputs/{number}" for number in range(render, 0, -1)]
    for directory in [*directories, "repo"]:
        content = read_file(tree, os.path.join(directory, relative))
        if content is not None:
            return content
    return None


def read_extension_files(tree):
    """Return the scripts and styles of the extensions, content to name."""
    files = {}
    for relative in sorted(list_files(tree, "repo")):
        if "_extensions" not in relative.split("/")[:-1]:
            continue
        if not relative.endswith((".js", ".css")):
            continue
        content = read_file(tree, os.path.join("repo", relative))
        text = join_white_space(decode(content or b""))
        if text:
            files.setdefault(text, relative)
    return files


def loaded_extension_files(page, tree, render, output, extension_files):
    """Return the names of the extension files that a page loads."""
    loaded = set()
    for link in page.links:
        content = read_link(tree, render, output, link)
        if content is not None:
            loaded.add(join_white_space(decode(content)))
    blocks = [join_white_space(block) for block in page.blocks]
    return {
        name
        for text, name in extension_files.items()
        if text in loaded or any(text in block for block in blocks)
    }


def run_tool(command, content):
    try:
        done = subprocess.run(
            command,
            input=content,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=TOOL_TIMEOUT,
            check=True,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise ToolError(f"{command[0]}: {type(error).__name__}") from error
    return decode(done.stdout)


def extract_text(family, suffix, content):
    if family == "pdf":
        return run_tool(["pdftotext", "-enc", "UTF-8", "-", "-"], content)
    if family in ("docx", "pptx"):
        return run_tool(
            ["pandoc", "--sandbox", "--from", suffix[1:], "--to", "plain"], content
        )
    return decode(content)


def split_words(text):
    return re.findall(r"\w+", re.sub(r"\d+", "0", text))


def compare_words(words_1, words_2):
    """Return the values of two lists of words, and their differences."""
    start = 0
    shortest = min(len(words_1), len(words_2))
    while start < shortest and words_1[start] == words_2[start]:
        start += 1
    end = 0
    while end < shortest - start and words_1[-1 - end] == words_2[-1 - end]:
        end += 1
    rest_1 = words_1[start : len(words_1) - end]
    rest_2 = words_2[start : len(words_2) - end]
    matched = start + end
    if max(len(rest_1), len(rest_2)) > ORDERED_WORDS_LIMIT:
        count_1, count_2 = Counter(rest_1), Counter(rest_2)
        matched += sum((count_1 & count_2).values())
        differences = [
            (" ".join((count_1 - count_2).elements()), ""),
            ("", " ".join((count_2 - count_1).elements())),
        ]
    else:
        differences = []
        matcher = SequenceMatcher(None, rest_1, rest_2, autojunk=False)
        for kind, from_1, to_1, from_2, to_2 in matcher.get_opcodes():
            if kind == "equal":
                matched += to_1 - from_1
            else:
                differences.append(
                    (" ".join(rest_1[from_1:to_1]), " ".join(rest_2[from_2:to_2]))
                )
    total = len(words_1) + len(words_2)
    scaled = SIMILARITY_SCALE * 2 * matched // total if total else SIMILARITY_SCALE
    longest = max(len(words_1), len(words_2))
    values = {
        "similarity": 1 if scaled == SIMILARITY_SCALE else scaled / SIMILARITY_SCALE,
        "words": longest,
        "different": longest - matched,
    }
    return values, [pair for pair in differences if any(pair)]


def read_plan(tree):
    content = read_file(tree, "render-plan.jsonl", DIAGNOSTICS_LIMIT)
    if content is None:
        raise NotComparable("there is no list of renders")
    targets = []
    try:
        for line in decode(content).splitlines():
            entry = json.loads(line)
            render = entry["render"]
            if type(render) is not int or render < 1:
                raise ValueError("render")
            for target in entry["targets"]:
                values = [target[key] for key in ("document", "format", "output")]
                if not all(isinstance(value, str) for value in values):
                    raise ValueError("target")
                targets.append((render, entry["document"] == "", *values))
    except (ValueError, KeyError, TypeError, RecursionError) as error:
        raise NotComparable("the list of renders is not valid") from error
    return targets


def find_output(files, document, output):
    """Return the main output of a document among the files of its render."""
    wanted = os.path.normpath(os.path.join(os.path.dirname(document), output))
    matches = [path for path in files if f"/{path}".endswith(f"/{wanted}")]
    return min(matches, key=lambda path: (path.count("/"), len(path), path), default="")


def find_other_output(files_2, files_1, document, output, path, directory):
    """Return the output of a document that Quarto 2 wrote to another path.

    Quarto 2 ignores `output-file` and `latex-output-dir`. A file that Quarto 1
    also writes is not the output of this document.
    """
    source_directory, name = os.path.split(document)
    suffix = os.path.splitext(path)[1]
    own_name = os.path.join(source_directory, os.path.splitext(name)[0] + suffix)
    own_directory = os.path.normpath(os.path.join(directory, source_directory, output))
    matches = [
        file
        for file in set(files_2) - set(files_1)
        if f"/{file}".endswith(f"/{own_name}") or file == own_directory
    ]
    return matches[0] if len(matches) == 1 else None


def read_render_patterns(tree, render_directory):
    """Return the patterns of `project.render`."""
    for name in PROJECT_FILES:
        content = read_file(tree, os.path.join(render_directory, name))
        if content is None:
            continue
        try:
            # The base loader accepts unknown tags, such as `!expr`.
            project = yaml.load(content, Loader=yaml.BaseLoader)["project"]
            patterns = project["render"]
        except (yaml.YAMLError, LookupError, TypeError, ValueError, RecursionError):
            return []
        # Quarto 2 ignores a value that is not a list.
        if not isinstance(patterns, list):
            return []
        return [pattern for pattern in patterns if isinstance(pattern, str)]
    return []


def matches_pattern(parts, pattern):
    if not pattern:
        return not parts
    if pattern[0] == "**":
        # Each `**` tries every depth, so a run of them counts as one.
        if pattern[1:2] == ["**"]:
            return matches_pattern(parts, pattern[1:])
        return any(
            matches_pattern(parts[start:], pattern[1:])
            for start in range(len(parts) + 1)
        )
    return (
        bool(parts)
        and fnmatchcase(parts[0], pattern[0])
        and matches_pattern(parts[1:], pattern[1:])
    )


def has_wildcard(text):
    return any(character in text for character in "*?[")


def is_left_out(document, patterns, project):
    """Return whether a project render of Quarto 2 does not take a document.

    These are the rules of `project/discovery.rs` and `glob/` in quarto-dev/q2:
    `*` stays in one directory, the default is `**/*.qmd`, a directory stands
    for its .qmd files, and a nested project needs a pattern that names it.
    """
    parts = os.path.normpath(document).split("/")
    nested = next(
        (
            parts[:depth]
            for depth in range(len(parts) - 1, 0, -1)
            if any(
                os.path.exists(os.path.join(project, *parts[:depth], name))
                for name in PROJECT_FILES
            )
        ),
        [],
    )
    if all(pattern.startswith("!") for pattern in patterns):
        patterns = ["**/*.qmd", *patterns]
    taken = False
    for text in patterns:
        excludes = text.startswith("!")
        path = os.path.normpath(text[excludes:].lstrip("/"))
        pattern = path.split("/")
        alternatives = [pattern]
        named = list(itertools.takewhile(lambda part: not has_wildcard(part), pattern))
        if named == pattern:
            alternatives.append([*pattern, "**", "*" if excludes else "*.qmd"])
        if not any(matches_pattern(parts, each) for each in alternatives):
            continue
        if excludes:
            return True
        taken = taken or named[: len(nested)] == nested
    return not taken


def compare_targets(tree_2, tree_1, render_directory):
    """Compare the outputs of all targets, or return None without a reference."""
    extension_files = read_extension_files(tree_1)
    patterns = read_render_patterns(tree_2, render_directory)
    files_of, files_2_of = {}, {}
    outputs = {"expected": 0, "missing": 0, "left_out": 0}
    expected_files, missing_files = set(), set()
    text = {}
    elements_1, elements_2 = Counter(), Counter()
    complete = True

    for render, is_project, document, name, output in read_plan(tree_2):
        directory = f"outputs/{render}"
        if render not in files_of:
            files_of[render] = list_files(tree_1, directory)
        path = find_output(files_of[render], document, output)
        content_1 = read_file(tree_1, os.path.join(directory, path)) if path else None
        if content_1 is None:
            continue
        label = f"- {document} ({name})"
        outputs["expected"] += 1
        path_2 = path
        content_2 = read_file(tree_2, os.path.join(directory, path))
        if content_2 is None:
            if is_project and is_left_out(
                document, patterns, os.path.join(tree_2, render_directory)
            ):
                outputs["left_out"] += 1
                report(f"{label}: Quarto 2 leaves this document out of the project")
                continue
            if render not in files_2_of:
                files_2_of[render] = list_files(tree_2, directory)
            path_2 = find_other_output(
                files_2_of[render],
                files_of[render],
                document,
                output,
                path,
                os.path.relpath(render_directory, "repo"),
            )
            if path_2:
                content_2 = read_file(tree_2, os.path.join(directory, path_2))
        if content_2 is None:
            outputs["missing"] += 1
            report(f"{label}: Quarto 2 does not write {path}")
            continue
        if path_2 != path:
            report(f"{label}: Quarto 2 writes {path_2} in place of {path}")

        suffix = os.path.splitext(path)[1].lower()
        family = FAMILIES.get(suffix)
        if family is None:
            complete = False
            report(f"{label}: the type {suffix} cannot be compared")
            continue
        lost = []
        if family == "html":
            page_1, page_2 = Page(content_1), Page(content_2)
            if page_1.has_reveal:
                family = "revealjs"
            scope_1, scope_2 = page_1.visible(family), page_2.visible(family)
            elements_1 += scope_1.elements
            elements_2 += scope_2.elements
            text_1, text_2 = "".join(scope_1.text), "".join(scope_2.text)
            loaded_1, loaded_2 = (
                loaded_extension_files(page, tree, render, output_path, extension_files)
                for page, tree, output_path in (
                    (page_1, tree_1, path),
                    (page_2, tree_2, path_2),
                )
            )
            expected_files |= loaded_1
            lost = sorted(loaded_1 - loaded_2)
            missing_files.update(lost)
        else:
            try:
                text_1, text_2 = (
                    extract_text(family, suffix, content)
                    for content in (content_1, content_2)
                )
            except ToolError as error:
                complete = False
                report(f"{label}: {error}")
                continue

        values, differences = compare_words(split_words(text_1), split_words(text_2))
        report(f"{label}: similarity {values['similarity']}")
        for old, new in differences[:REPORTED_DIFFERENCES]:
            half = REPORTED_CHARACTERS // 2
            report(f"  Quarto 1: '{old[:half]}', Quarto 2: '{new[:half]}'")
        for lost_name in lost:
            report(f"  Quarto 2 does not load {lost_name}")
        text[family] = min(
            text.get(family, values),
            values,
            key=lambda value: (value["similarity"], -value["different"]),
        )

    if not outputs["expected"]:
        return None
    return {
        "state": "done" if complete else "not-comparable",
        "outputs": outputs,
        "files": {"expected": len(expected_files), "missing": len(missing_files)},
        "text": text,
        "elements": {"quarto_1": elements_1, "quarto_2": elements_2},
    }


def get_message(diagnostic):
    """Return the problem of a diagnostic, or its title without a problem."""
    for value in (diagnostic.get("problem"), diagnostic.get("title")):
        if isinstance(value, dict):
            value = value.get("content")
        if isinstance(value, str) and value.strip():
            return join_white_space(value)
    return ""


def without_position(message):
    """Return a message without a `(path:line)`, which differs by version."""
    return re.sub(r" ?\([^()]*:\d+\)", "", join_white_space(message))


def count_codes(codes):
    """Return the unique codes up to the limit, and the number of warnings
    that have no place in them.
    """
    unique = sorted(
        {code for code in codes if code},
        key=lambda code: [int(number) for number in code.split("-")[1:]],
    )
    return unique[:CODES_LIMIT], codes.count(None) + len(unique[CODES_LIMIT:])


def read_warnings(tree_2, tree_1):
    log = read_file(tree_1, "logs/reference.log") or b""
    reference = without_position(re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", decode(log)))
    diagnostics = read_file(tree_2, "logs/q2-diagnostics.jsonl", DIAGNOSTICS_LIMIT)
    codes, new_codes = [], []
    for line in decode(diagnostics or b"").splitlines():
        try:
            diagnostic = json.loads(line)
        except (ValueError, RecursionError):
            continue
        if not isinstance(diagnostic, dict):
            continue
        if diagnostic.get("kind") not in (None, "warning", "error"):
            continue
        message = get_message(diagnostic)
        code = diagnostic.get("code")
        if message.startswith(PANDOC_MARK) or (
            code is None and diagnostic.get("title") in COMPILER_TITLES
        ):
            continue
        if not (
            isinstance(code, str)
            and len(code) <= 20
            and re.fullmatch(r"Q-[0-9]+-[0-9]+", code)
        ):
            code = None
        codes.append(code)
        message = without_position(message)
        if len(message) < MINIMUM_MESSAGE or message not in reference:
            new_codes.append(code)
    all_codes, uncoded = count_codes(codes)
    all_new_codes, new_uncoded = count_codes(new_codes)
    return {
        "codes": all_codes,
        "uncoded": uncoded,
        "new_codes": all_new_codes,
        "new_uncoded": new_uncoded,
    }


def main():
    tree_2, tree_1, render_directory = sys.argv[1:]
    try:
        comparison = compare_targets(tree_2, tree_1, render_directory)
        if comparison is None:
            report("Quarto 1 writes no output to compare with.")
            comparison = {"state": "no-reference"}
        else:
            comparison["warnings"] = read_warnings(tree_2, tree_1)
    except NotComparable as error:
        report(f"The outputs cannot be compared: {error}.")
        comparison = {"state": "not-comparable"}
    print(json.dumps(comparison, separators=(",", ":")))


main()
