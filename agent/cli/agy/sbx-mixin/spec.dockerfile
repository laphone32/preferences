# syntax=docker/dockerfile:1
FROM scratch
COPY --chmod=0755 sbx-mcp-bridge /usr/local/bin/sbx-mcp-bridge
