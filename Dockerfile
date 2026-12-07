# OpenTelemetry PHP SDK + WordPress auto-instrumentation, built once here and
# copied into the final image (vendor/ is pure PHP, so building with the
# composer image's PHP version is fine). --ignore-platform-req because the
# builder lacks the opentelemetry C extension the final image installs.
# Keep this stage identical in Dockerfile.alpine.
FROM composer:2 AS otel-sdk
WORKDIR /otel
RUN set -eux; \
    composer init --no-interaction --name miloszarsky/otel-sdk --stability beta; \
    composer config prefer-stable true; \
    composer config allow-plugins.php-http/discovery false; \
    composer require --no-interaction --no-progress \
        --ignore-platform-req=ext-opentelemetry \
        open-telemetry/sdk \
        open-telemetry/exporter-otlp \
        open-telemetry/opentelemetry-auto-wordpress \
        guzzlehttp/guzzle; \
    # opentelemetry-auto-wordpress 0.3.0 (and upstream main as of 2026-12) has two
    # bugs in the wp_initial_constants pre hook (root span): HttpAttributes is used
    # without an import, and ClientAttributes::SERVER_* is used (no import; the
    # constants live in ServerAttributes). The hook runs on every request even with
    # OTEL_PHP_AUTOLOAD_ENABLED=false and logs "pre hook threw exception". Fix both;
    # each step is a no-op once upstream fixes it.
    f=vendor/open-telemetry/opentelemetry-auto-wordpress/src/WordpressInstrumentation.php; \
    if grep -q 'HttpAttributes::' "$f" && ! grep -q '^use OpenTelemetry\\SemConv\\Attributes\\HttpAttributes;' "$f"; then \
        sed -i '/^use OpenTelemetry\\SemConv\\Attributes\\UrlAttributes;/i use OpenTelemetry\\SemConv\\Attributes\\HttpAttributes;' "$f"; \
        grep -q '^use OpenTelemetry\\SemConv\\Attributes\\HttpAttributes;' "$f"; \
    fi; \
    sed -i -e 's/ClientAttributes::SERVER_ADDRESS/ServerAttributes::SERVER_ADDRESS/g' \
        -e 's/ClientAttributes::SERVER_PORT/ServerAttributes::SERVER_PORT/g' "$f"; \
    if grep -q 'ClientAttributes::' "$f"; then echo "unpatched ClientAttributes in $f" >&2; exit 1; fi; \
    php -l "$f"; \
    composer dump-autoload --optimize --classmap-authoritative

# Use the latest stable Debian as the base image
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive

# Install runtime packages, configure Sury, install PHP, then purge transient
# build-only packages (curl/gnupg/lsb-release) in the same layer so they
# don't ship in the final image. `apt-get upgrade` first so a stale
# debian:trixie-slim tag can't ship packages that already have security
# fixes (mirrors `apk upgrade` in Dockerfile.alpine; the scheduled rescan
# relies on rebuilds picking them up).
RUN set -eux; \
    apt-get update; \
    apt-get upgrade -y; \
    apt-get install -y --no-install-recommends \
        apache2 \
        ca-certificates \
        tini; \
    savedAptMark="$(apt-mark showmanual)"; \
    apt-get install -y --no-install-recommends \
        curl \
        gnupg \
        lsb-release; \
    curl -sSLo /usr/share/keyrings/deb.sury.org-php.gpg https://packages.sury.org/php/apt.gpg; \
    echo "deb [signed-by=/usr/share/keyrings/deb.sury.org-php.gpg] https://packages.sury.org/php/ $(lsb_release -sc) main" \
        > /etc/apt/sources.list.d/php.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        php8.5-fpm \
        php8.5-mysql \
        php8.5-gd \
        php8.5-curl \
        php8.5-mbstring \
        php8.5-xml \
        php8.5-zip \
        php8.5-intl \
        php8.5-soap \
        php8.5-imagick \
        php8.5-bcmath \
        php8.5-opentelemetry \
        php8.5-protobuf; \
    apt-mark auto curl gnupg lsb-release > /dev/null; \
    apt-get purge -y --auto-remove -o APT::AutoRemove::RecommendsImportant=false; \
    apt-mark manual $savedAptMark > /dev/null; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*

# Custom configuration files
COPY custom-php.ini /etc/php/8.5/fpm/conf.d/99-custom.ini
COPY apache-vhost.conf /etc/apache2/sites-available/000-default.conf

# OpenTelemetry SDK bundle (loaded via auto_prepend_file in custom-php.ini).
COPY --from=otel-sdk /otel /opt/otel-php

# FPM clears container env vars by default; the OTel SDK is configured
# entirely through OTEL_* env vars, so let them through.
RUN { \
        echo '[www]'; \
        echo 'clear_env = no'; \
    } > /etc/php/8.5/fpm/pool.d/zz-docker.conf

# Tracing is opt-in: set OTEL_PHP_AUTOLOAD_ENABLED=true and
# OTEL_EXPORTER_OTLP_ENDPOINT to activate (see README).
ENV OTEL_PHP_AUTOLOAD_ENABLED=false \
    OTEL_SERVICE_NAME=wordpress \
    OTEL_TRACES_EXPORTER=otlp \
    OTEL_METRICS_EXPORTER=none \
    OTEL_LOGS_EXPORTER=none \
    OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf

# Apache modules (headers added for the security-header directives in the vhost).
RUN a2enmod rewrite proxy_fcgi setenvif remoteip headers

# Harden Apache banner.
RUN sed -i 's/^ServerTokens .*/ServerTokens Prod/' /etc/apache2/conf-available/security.conf && \
    sed -i 's/^ServerSignature .*/ServerSignature Off/' /etc/apache2/conf-available/security.conf

# Send logs to Docker's stdout/stderr.
RUN ln -sf /dev/stdout /var/log/apache2/access.log && \
    ln -sf /dev/stderr /var/log/apache2/error.log

WORKDIR /var/www/html

EXPOSE 80

# tini reaps zombies and (-g) forwards SIGTERM to the whole process group,
# so both Apache and PHP-FPM shut down cleanly on `docker stop`.
ENTRYPOINT ["/usr/bin/tini", "-g", "--"]
CMD ["sh", "-c", "php-fpm8.5 --nodaemonize & apache2ctl -D FOREGROUND"]
