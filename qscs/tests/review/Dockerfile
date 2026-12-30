# This image is only for running the disposable review, never for serving traffic.
FROM docker.io/spooksystems/qscs:4.3.69@sha256:16d8a56d69429d78a6f69e44c5fb874f4e5900fbedc34ced1e16a4f44c424b6f AS release
FROM docker.io/library/node:22-alpine@sha256:b68355f52e69a1401b0dfa53f8655f4fe906cf92729e6a5a4b25966de109c975
COPY --from=release /usr/local/bin/qscs /usr/local/bin/qscs
COPY --from=release /usr/share/qscs /usr/share/qscs
WORKDIR /review
COPY review.mjs identity.mjs federation.mjs delivery.mjs routes.mjs ./
USER 10001:10001
ENTRYPOINT ["node", "review.mjs"]
