"""Declare Quarto 2 in the project files below a directory.

Usage: python3 -I - <root> < declare-quarto-2.py

A project file that has no `quarto-required` key gets `quarto-required: "^2"`.
A file that cannot take the key keeps its content.
"""

import os
import stat
import sys

import yaml

NAMES = ("_quarto.yml", "_quarto.yaml")
SKIPPED_DIRECTORIES = frozenset((".git", ".venv", "_extensions"))
KEY = "quarto-required"
VALUE = "^2"


def with_key(data):
    """Return the content with the key added, or None when the key is there.

    Raise an exception when the content cannot take the key.
    """
    original = yaml.safe_load(data)
    if original is None:
        original = {}
    if not isinstance(original, dict):
        raise TypeError("the top level is not a mapping")
    if KEY in original:
        return None
    newline = b"\r\n" if b"\r\n" in data else b"\n"
    if data and not data.endswith(b"\n"):
        data += newline
    data += f'{KEY}: "{VALUE}"'.encode() + newline
    if yaml.safe_load(data) != {**original, KEY: VALUE}:
        raise ValueError("the added line changes the content")
    return data


def declare(path, name):
    """Add the key to one file, and say what happened."""
    try:
        with open(path, "rb") as file:
            data = with_key(file.read())
        if data is None:
            return
        with open(path, "wb") as file:
            file.write(data)
    # The repository under test controls the content, and PyYAML also raises
    # errors that are not YAMLError. One bad file must not stop the others.
    except Exception:  # noqa: BLE001 (untrusted input, see above)
        print(f"Could not declare Quarto 2 in {name}.")
        return
    print(f"Declared Quarto 2 in {name}.")


def main(root):
    for directory, directories, files in os.walk(root):
        directories[:] = sorted(set(directories) - SKIPPED_DIRECTORIES)
        for file in NAMES:
            path = os.path.join(directory, file)
            if file in files and stat.S_ISREG(os.lstat(path).st_mode):
                declare(path, os.path.relpath(path, root))


if __name__ == "__main__":
    main(sys.argv[1])
