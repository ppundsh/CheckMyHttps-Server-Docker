FROM php:8.3-fpm-alpine

RUN apk add --no-cache icu-libs \
    && apk add --no-cache --virtual .build-deps $PHPIZE_DEPS g++ icu-dev \
    && docker-php-ext-install intl \
    && apk del .build-deps

RUN echo 'expose_php = Off' > /usr/local/etc/php/conf.d/security.ini

COPY zz-ondemand.conf /usr/local/etc/php-fpm.d/zz-ondemand.conf
