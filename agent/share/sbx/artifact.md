## Files for the user to view

The user reads your output in a terminal on the host and opens file paths by clicking them. Only paths that are shared with the host can be opened.

- Write every file meant for the user to open (HTML pages, images, plots, reports, PDFs, exported documents) under `{{ARTIFACT_DIR}}/<short-task-name>/`. This folder is shared with the host at the same path.
- Keep everything such a file needs (images, CSS, JS, data) in that same folder and reference it with relative paths.
- When you mention one of these files, give its full absolute path so it can be clicked.
- Use `/tmp` or a scratchpad only for intermediate files the user does not need to open.
