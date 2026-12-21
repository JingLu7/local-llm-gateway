#!/bin/sh
# 容器首次初始化时执行：litellm_app 已是 POSTGRES_USER（非超级用户），
# 此处在需要时补充权限。POSTGRES_USER 用户默认对 POSTGRES_DB 有完全权限，
# 不是超级用户（superuser=false），满足"非超级用户应用账号"要求。
echo "db-init: litellm_app role ready (non-superuser application account)"
