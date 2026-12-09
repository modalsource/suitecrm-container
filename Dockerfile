# Stage 1: Download SuiteCRM zip
FROM alpine/curl:latest AS builder

ARG SUITECRM_VERSION=7.15.2

RUN curl -fsSL -o /suitecrm.zip \
    "https://github.com/SuiteCRM/SuiteCRM/releases/download/v${SUITECRM_VERSION}/SuiteCRM-${SUITECRM_VERSION}.zip"

# Italian language pack, official SuiteCRM community translations. Released per
# SuiteCRM minor line (7.15), not per patch version.
RUN curl -fsSL -o /it_IT.zip \
    "https://sourceforge.net/projects/suitecrmtranslations/files/7.15/it_IT_SuiteCRM_lang_7.15.zip/download"

# Stage 2: PHP 8.4 Alpine + Apache httpd + PHP-FPM
FROM php:8.4.28-fpm-alpine3.24

ARG SUITECRM_VERSION

# Runtime system dependencies (Alpine)
# unzip serve all'estrazione in docker-entrypoint.sh; zip/git sono disponibili
# come comandi nel container (es. per patch manuali o integrazioni git).
#
# Alpine backports security fixes (e.g. curl, expat) without changing the pinned
# base image. CI passes a unique value on every build so this layer is never
# served from cache and `apk upgrade` always installs the patched packages.
ARG APK_UPGRADE_CACHE_BUST=local
RUN echo "apk upgrade cache-bust: ${APK_UPGRADE_CACHE_BUST}" \
    && apk update && apk upgrade --no-cache \
    && apk add --no-cache \
        apache2 \
        apache2-proxy \
        apache2-utils \
        curl \
        unzip \
        zip \
        git \
        bash \
        freetype \
        libjpeg-turbo \
        libpng \
        libldap \
        openldap \
        libzip \
        oniguruma \
        icu-libs \
        libxml2 \
        ca-certificates \
    && rm -rf /var/cache/apk/*

# Build PHP extensions, then nuke build-deps in the same layer
RUN set -eux; \
    apk add --no-cache --virtual .build-deps \
        freetype-dev \
        libjpeg-turbo-dev \
        libpng-dev \
        openldap-dev \
        libzip-dev \
        oniguruma-dev \
        icu-dev \
        libxml2-dev \
    ; \
    docker-php-ext-configure gd --with-freetype --with-jpeg; \
    docker-php-ext-install -j$(nproc) \
        mysqli \
        pdo_mysql \
        gd \
        mbstring \
        zip \
        bcmath \
        calendar \
        intl \
        ldap \
        soap \
    ; \
    apk del .build-deps; \
    rm -rf /var/cache/apk/* /tmp/*

# Enable Apache modules and configure for PHP-FPM + SuiteCRM.
# The container runs as www-data (uid 82), so:
#   - Listen 8080: unprivileged users cannot bind ports < 1024 (Kubernetes).
#   - logs go to stdout/stderr: /var/log/apache2 is not writable by www-data.
#   - PidFile stays /run/apache2/httpd.pid (see chown below).
RUN set -eux; \
    sed -i 's/#LoadModule rewrite_module/LoadModule rewrite_module/' /etc/apache2/httpd.conf; \
    sed -i 's/#LoadModule proxy_module/LoadModule proxy_module/' /etc/apache2/httpd.conf; \
    sed -i 's/#LoadModule proxy_fcgi_module/LoadModule proxy_fcgi_module/' /etc/apache2/httpd.conf; \
    sed -i 's/DirectoryIndex index.html/DirectoryIndex index.php index.html/' /etc/apache2/httpd.conf; \
    sed -i 's/^User apache/User www-data/' /etc/apache2/httpd.conf; \
    sed -i 's/^Group apache/Group www-data/' /etc/apache2/httpd.conf; \
    sed -i 's/^Listen 80/Listen 8080/' /etc/apache2/httpd.conf; \
    sed -i 's/^#ServerName www.example.com:80/ServerName localhost:8080/' /etc/apache2/httpd.conf; \
    sed -i 's|^ErrorLog logs/error.log|ErrorLog /proc/self/fd/2|' /etc/apache2/httpd.conf; \
    sed -i 's|^[[:space:]]*CustomLog logs/access.log combined|    CustomLog /proc/self/fd/1 combined|' /etc/apache2/httpd.conf; \
    sed -i 's|/var/www/localhost/htdocs|/var/www/html|g' /etc/apache2/httpd.conf

# PID file directory used by httpd (-k start/stop in the entrypoint).
# Must be writable by the non-root runtime user.
RUN mkdir -p /run/apache2 && chown www-data:www-data /run/apache2

# PHP-FPM pool config (use same uid/gid as Apache).
# When the container runs non-root these directives are ignored with a NOTICE;
# they are kept so the image still works when explicitly started as root
# (e.g. one-off volume repairs with `docker run --user 0`).
RUN set -eux; \
    { \
        echo '[www]'; \
        echo 'user = www-data'; \
        echo 'group = www-data'; \
        echo 'listen = 127.0.0.1:9000'; \
        echo 'pm = dynamic'; \
        echo 'pm.max_children = 10'; \
        echo 'pm.start_servers = 2'; \
        echo 'pm.min_spare_servers = 1'; \
        echo 'pm.max_spare_servers = 5'; \
    } > /usr/local/etc/php-fpm.d/zzz-suitecrm.conf

# Apache: PHP-FPM handler via proxy_fcgi
RUN set -eux; \
    { \
        echo '<FilesMatch \.php$>'; \
        echo '    SetHandler "proxy:fcgi://127.0.0.1:9000"'; \
        echo '</FilesMatch>'; \
    } > /etc/apache2/conf.d/php-fpm.conf

# Apache: allow .htaccess overrides in SuiteCRM
RUN set -eux; \
    { \
        echo '<Directory /var/www/html>'; \
        echo '    AllowOverride All'; \
        echo '</Directory>'; \
    } > /etc/apache2/conf.d/suitecrm-dir.conf

# Copy SuiteCRM zip (estratto all'avvio da docker-entrypoint.sh)
COPY --from=builder /suitecrm.zip /usr/src/suitecrm.zip

# Italian language pack, installed via Module Loader by docker-entrypoint.sh
COPY --from=builder /it_IT.zip /usr/src/it_IT.zip

# PHP configuration overrides for SuiteCRM
RUN { \
        echo "upload_max_filesize = 100M"; \
        echo "post_max_size = 100M"; \
        echo "max_execution_time = 600"; \
        echo "max_input_vars = 3000"; \
        echo "memory_limit = 256M"; \
        echo "error_reporting = E_ALL & ~E_DEPRECATED & ~E_STRICT & ~E_NOTICE"; \
        echo "display_errors = Off"; \
        echo "log_errors = On"; \
    } > /usr/local/etc/php/conf.d/suitecrm.ini

# Remove PEAR, dev headers, build scripts (not needed at runtime)
RUN rm -rf \
        /usr/local/include/php \
        /usr/local/lib/php/PEAR \
        /usr/local/lib/php/build \
        /usr/local/lib/php/test \
        /usr/local/lib/php/doc \
        /usr/local/lib/php/Archive \
        /usr/local/lib/php/Console \
        /usr/local/lib/php/OS \
        /usr/local/lib/php/Structures \
        /usr/local/lib/php/XML \
        /usr/local/lib/php/data \
        /usr/local/lib/php/PEAR.php \
        /usr/local/lib/php/System.php \
        /usr/local/lib/php/pearcmd.php \
        /usr/local/lib/php/peclcmd.php \
        /usr/local/bin/pear \
        /usr/local/bin/peardev \
        /usr/local/bin/pecl \
        /usr/local/bin/phpize \
        /usr/local/bin/php-config \
        /usr/local/etc/pear.conf

WORKDIR /var/www/html

# Docroot must be writable by the runtime user (the base image ships it as
# www-data with mode 1777; drop the sticky world-writable bit).
RUN chown www-data:www-data /var/www/html && chmod 775 /var/www/html

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

# Run as non-root by default: works with Kubernetes runAsNonRoot and with
# Docker/Compose `user: "82:82"`. UID/GID 82 is Alpine's www-data, which is
# already used by Apache and PHP-FPM.
USER 82:82

ENTRYPOINT ["docker-entrypoint.sh"]
EXPOSE 8080

CMD ["httpd", "-D", "FOREGROUND"]
