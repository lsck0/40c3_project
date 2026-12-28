env-encrypt:
    umask 077 && age --encrypt --passphrase --output .new.env plain.env && mv .new.env .env

env-decrypt:
    umask 077 && age --decrypt --output .new.env .env && mv .new.env plain.env
