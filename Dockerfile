FROM dunglas/frankenphp:1-php8.4 AS base

ARG version=master

ENV SERVER_NAME=:80
ENV MAX_REQUESTS=:1000

# Enable PHP production settings
#RUN mv "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini"

RUN export DEBIAN_FRONTEND=noninteractive
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get -y update
RUN apt-get -y install git build-essential cmake libwxgtk3.2-dev libproj-dev wget libgdal-dev

# GDAL 3.12.x is the newest line that still ships the MIN/MAX/ABS macros and char** metadata API the
# MapServer rsvg_fix branch (2024-09 main) relies on. Moving to GDAL >= 3.13 needs that fork rebased on
# upstream MapServer >= 8.4 first.
ENV GDAL_VERSION=3.12.4
# Apache Arrow/Parquet libs for the GDAL (Geo)Parquet driver. Pinned to a release
# verified to build with the GDAL version above; a newer Arrow major may break the
# GDAL build, so bump the two together and rebuild the gdal3 stage.
ENV ARROW_VERSION=25.0.1-1

ENV DEBIAN_CODENAME=trixie

WORKDIR /

RUN wget -q https://packages.apache.org/artifactory/arrow/debian/apache-arrow-apt-source-latest-${DEBIAN_CODENAME}.deb \
    && apt-get install -y ./apache-arrow-apt-source-latest-${DEBIAN_CODENAME}.deb \
    && rm apache-arrow-apt-source-latest-${DEBIAN_CODENAME}.deb \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        libarrow-dev=${ARROW_VERSION} \
        libarrow-compute-dev=${ARROW_VERSION} \
        libarrow-acero-dev=${ARROW_VERSION} \
        libarrow-dataset-dev=${ARROW_VERSION} \
        libparquet-dev=${ARROW_VERSION} \
    && rm -rf /var/lib/apt/lists/*

RUN wget -q "https://download.osgeo.org/gdal/${GDAL_VERSION}/gdal$(echo ${GDAL_VERSION} | tr -d .).zip" -O gdal.zip \
    && unzip gdal.zip \
    && rm gdal.zip

WORKDIR /gdal-$GDAL_VERSION/build

# Build GDAL with LibKML and Arrow/Parquet (GeoParquet). The GDAL_USE_*
# flags make the build fail loudly instead of silently dropping the drivers.
ENV GDAL_PYTHON_BINDINGS_WITHOUT_NUMPY=YES
RUN cmake -DBUILD_PYTHON_BINDINGS=OFF -DWITH_LIBKML=YES \
    -DGDAL_USE_ARROW=ON -DGDAL_USE_PARQUET=ON -DGDAL_USE_ARROWDATASET=ON \
    -DCMAKE_BUILD_TYPE=Release .. \
    && cmake --build . -j"$(nproc)" \
    && cmake --build . --target install \
    && ln -s /usr/local/bin/ogr2ogr /usr/bin/ogr2ogr

WORKDIR /
RUN rm -rf /gdal-$GDAL_VERSION

# Install ogr2postgis for importing of geo spatial files
RUN cd ~ &&\
    git clone https://github.com/mapcentia/ogr2postgis.git --branch master &&\
    cd ogr2postgis &&\
    mkdir build &&\
    cd build &&\
    cmake .. && make && make install

# Install PHP extensions
RUN install-php-extensions \
    gd \
    dba \
	redis-6.3.0 \
	zip \
	pgsql \
	pdo_pgsql \
    pdo_sqlite \
    pq \
    uv \
    uv \
	opcache \
	zmq \
    parallel \
    pcntl

WORKDIR /app

RUN git clone      --branch $version https://github.com/mapcentia/geocloud2.git

# Instal composer
RUN set -e; cd geocloud2/app \
    && EXPECTED_SIGNATURE="$(php -r "echo file_get_contents('https://composer.github.io/installer.sig');")" \
    && php -r "copy('https://getcomposer.org/installer', 'composer-setup.php');" \
    && ACTUAL_SIGNATURE="$(php -r "echo hash_file('sha384', 'composer-setup.php');")" \
    && if [ "$EXPECTED_SIGNATURE" != "$ACTUAL_SIGNATURE" ]; then echo 'Installer corrupt' >&2; rm composer-setup.php; exit 1; fi \
    && php composer-setup.php \
    && php -r "unlink('composer-setup.php');"


###############################################################################
# Node.js
###############################################################################
RUN curl -sL https://deb.nodesource.com/setup_24.x -o nodesource_setup.sh &&\
    bash nodesource_setup.sh &&\
    apt-get install -y nodejs

RUN cd geocloud2 &&\
    npm install &&\
    npm run build &&\
    npm run hacks

ADD conf/App.php           /app/geocloud2/app/conf/App.php
ADD conf/Connection.php    /app/geocloud2/app/conf/Connection.php

# Install GC2-app
ENV VITE_GC2_CLIENT_ID=gc2-cli
ENV VITE_GC2_HOST="http://localhost:81"
ENV VITE_GC2_WS_HOST="ws://localhost:82"
ENV VITE_BASE_PATH="/app/"
ENV VITE_CLIENT_FIRST_ENABLED=true

RUN	git clone https://github.com/mapcentia/gc2-app.git --branch main /app/geocloud2/gc2-app &&\
    ln -s /app/geocloud2/gc2-app/dist/ /app/geocloud2/public/app

# Build GC2-app
RUN cd /app/geocloud2/gc2-app \
    && git pull \
    && npm install \
    && npm run build

###############################################################################
# HTTP
###############################################################################
FROM base AS http

ADD CaddyFile /etc/frankenphp/Caddyfile

###############################################################################
# Event
###############################################################################
FROM base AS event

HEALTHCHECK NONE

CMD ["/usr/local/bin/php", "-f", "/app/geocloud2/app/event/main.php"]

###############################################################################
# Cron
###############################################################################
FROM base AS cron

HEALTHCHECK NONE

RUN apt-get -y update && apt-get -y install cron

# Gives cron jobs the container's environment back (see gc2-env.sh).
ADD gc2-env.sh /usr/local/bin/gc2-env
RUN chmod +x /usr/local/bin/gc2-env

# The workers that run as www-data (search, snapshot, view refresh) write logs under app/tmp/<database>/.
RUN chown www-data:www-data /app/geocloud2/app/tmp

# Run scheduler
RUN crontab -l 2>/dev/null | { cat; echo "* * * * * /usr/local/bin/gc2-env /usr/local/bin/php -f /app/geocloud2/app/scripts/scheduler.php > /proc/1/fd/1 2>/proc/1/fd/2"; } | crontab
RUN crontab -l 2>/dev/null | { cat; echo "0 0 * * * /usr/local/bin/gc2-env /usr/local/bin/php -f /app/geocloud2/app/scripts/clean_tmp_dir.php > /proc/1/fd/1 2>/proc/1/fd/2"; } | crontab
RUN crontab -l 2>/dev/null | { cat; echo "0 0 * * * /usr/local/bin/gc2-env /usr/local/bin/php -f /app/geocloud2/app/scripts/clean_scheduler_tables.php > /proc/1/fd/1 2>/proc/1/fd/2"; } | crontab
RUN crontab -l 2>/dev/null | { cat; echo "* * * * * /usr/local/bin/gc2-env /usr/local/bin/php -f /app/geocloud2/app/scripts/function_scheduler.php > /proc/1/fd/1 2>/proc/1/fd/2"; } | crontab
RUN crontab -l 2>/dev/null | { cat; echo "* * * * * /usr/local/bin/gc2-env /usr/local/bin/php -f /app/geocloud2/app/scripts/function_event_dispatcher.php > /proc/1/fd/1 2>/proc/1/fd/2"; } | crontab
RUN crontab -l 2>/dev/null | { cat; echo "* * * * * /usr/local/bin/gc2-env /usr/local/bin/php -f /app/geocloud2/app/scripts/function_worker.php > /proc/1/fd/1 2>/proc/1/fd/2"; } | crontab
RUN crontab -l 2>/dev/null | { cat; echo "* * * * * /usr/local/bin/gc2-env flock -n /tmp/snapshot_worker.lock php -f /app/geocloud2/app/scripts/snapshot_worker.php > /proc/1/fd/1 2>&1"; } | crontab
RUN crontab -l 2>/dev/null | { cat; echo "* * * * * /usr/local/bin/gc2-env flock -n /tmp/search_worker.lock php -f /app/geocloud2/app/scripts/search_worker.php > /proc/1/fd/1 2>&1"; } | crontab
RUN crontab -l 2>/dev/null | { cat; echo "* * * * * /usr/local/bin/gc2-env flock -n -o /tmp/view_refresh_worker.lock php -f /app/geocloud2/app/scripts/view_refresh_worker.php > /proc/1/fd/1 2>&1"; } | crontab
# (Optional) finalize crontab
RUN crontab -l 2>/dev/null | { cat; echo ""; } | crontab

# Save the container's environment to /run/gc2-env (read by gc2-env) before starting cron.
# HOME, USER etc. are left out, so a job keeps the ones of the user it runs as.
CMD ["sh", "-c", "umask 027 && export -p | grep -vE '^export (HOME|PWD|OLDPWD|USER|LOGNAME|SHELL|SHLVL|_)=' > /run/gc2-env && chgrp www-data /run/gc2-env && exec /usr/sbin/cron -f"]

###############################################################################
# MapServer
###############################################################################

FROM mapcentia/mapserver:php8.4-trixie-2 AS mapserver

ARG version=master

# Checkout tag
RUN git pull &&\
    git checkout $version

RUN npm install &&\
    npm run build &&\
    npm run hacks

RUN cat <<'EOF' > app/conf/App.php
<?php
namespace app\conf;
class App
{
    static $param = [
        "path" => "/var/www/geocloud2/",
    ];
    function __construct()
    {
        // This is the autoload function and include path setting. No need to fiddle with this.
        spl_autoload_register(function ($className) {
            $ds = DIRECTORY_SEPARATOR;
            $dir = App::$param['path'];
            $className = strtr($className, '\\', $ds);
            $file = "{$dir}{$className}.php";
            if (is_readable($file)) {
                require_once $file;
            }
        });
        set_include_path(get_include_path() . PATH_SEPARATOR . App::$param['path'] . PATH_SEPARATOR . App::$param['path'] . "app" . PATH_SEPARATOR . App::$param['path'] . "app/libs/PEAR/");
    }
}
EOF

# The scripts run from cron here connect to the database: the POSTGRES_* variables are read through this class.
ADD conf/Connection.php    /var/www/geocloud2/app/conf/Connection.php

# Keep app/wms/mapcache/mapcache.conf in sync with the per-database MapCache xml files (replaces the
# watch_mapcache_changes.sh + reload.js watcher). Runs as root: it validates and gracefully reloads Apache.
RUN crontab -l 2>/dev/null | { cat; echo "* * * * * /usr/bin/php -f /var/www/geocloud2/app/scripts/mapcache_conf.php > /proc/1/fd/1 2>&1"; } | crontab
# Tile seeding runs here and not in the cron image: mapcache_seed, the MapCache xml files and the tile
# cache are all in this container. gc2-env gives the job the container's environment (POSTGRES_*).
RUN crontab -l 2>/dev/null | { cat; echo "* * * * * sudo -u www-data /usr/local/bin/gc2-env flock -n -o /tmp/seed_worker.lock /usr/bin/php -f /var/www/geocloud2/app/scripts/seed_worker.php > /proc/1/fd/1 2>&1"; } | crontab
# (Optional) finalize crontab
RUN crontab -l 2>/dev/null | { cat; echo ""; } | crontab

# Gives cron jobs the container's environment back (see gc2-env.sh).
ADD gc2-env.sh /usr/local/bin/gc2-env
RUN chmod +x /usr/local/bin/gc2-env

# Save the container's environment to /run/gc2-env (read by gc2-env), then hand over to the image's own
# entrypoint. HOME, USER etc. are left out, so a job keeps the ones of the user it runs as.
# Setting ENTRYPOINT clears the CMD of the base image, so it is repeated here.
ENTRYPOINT ["sh", "-c", "umask 027 && export -p | grep -vE '^export (HOME|PWD|OLDPWD|USER|LOGNAME|SHELL|SHLVL|_)=' > /run/gc2-env && chgrp www-data /run/gc2-env && exec /entrypoint.sh \"$@\"", "--"]
CMD ["/usr/bin/supervisord", "-c", "/etc/supervisor/conf.d/supervisord.conf"]
