# Insert one explanatory comment line directly above the `ignore: |` key in .yamllint.yaml and change nothing else.

Run `f8d85bee-acae-4ed0-a088-6f49e34909dd` · workflow `adw_plan_build_test`

## Request

Ticket #7: Explain the yamllint ignore list in a comment

Add one comment line directly above the ignore: key in .yamllint.yaml saying why these paths are skipped: terraform/ is a nested clone of another repository, and *.j2, *.gotmpl and **/templates/** are templates, not YAML. Change nothing else in the file.

## Steps

1. In .yamllint.yaml, insert a new line between the blank line 11 and `ignore: |` on line 12. The new line is a top-level comment with no indent, for example: `# Skipped: terraform/ is a nested clone of another repository; *.j2, *.gotmpl and **/templates/** are templates, not YAML.`
2. Leave every other line byte-for-byte unchanged. That includes the blank line above the comment, the ignore patterns (terraform/, *.j2, *.gotmpl, **/templates/**), the 2-space pattern indent and the trailing newline. Do not reflow the other comments.

## Files

- .yamllint.yaml

## Acceptance

- The line directly above `ignore: |` in .yamllint.yaml is a `#` comment. It says terraform/ is a nested clone of another repository and that *.j2, *.gotmpl and **/templates/** are templates, not YAML.
- The diff for .yamllint.yaml is exactly one added line. It has no deletions and no other modified lines.
- The ignore: block still lists terraform/, *.j2, *.gotmpl and **/templates/** in that order.
- The file is still valid YAML and passes the gate (`just check`, which runs yamllint with the pre-commit hooks). The comment adds no yamllint violation, because line-length is disabled and the comment sits at column 0.
