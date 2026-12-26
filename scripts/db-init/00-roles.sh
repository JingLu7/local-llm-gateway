#!/bin/sh
# 容器首次初始化时执行。本脚本不做任何权限变更，只陈述事实。
#
# 事实（2026-12-25 实测）：postgres:16-alpine 的 POSTGRES_USER（本仓库为
# litellm_app）按设计就是超级用户：rolsuper=t、rolcreatedb=t、rolcreaterole=t。
# 此前版本对角色权限的表述与事实不符，已修正（issue #16）。
#
# 为什么保留超级用户而不在此降权：
# - scripts/restore.sh 需要 CREATE DATABASE / DROP SCHEMA 等超级用户权限做
#   恢复演练；LiteLLM 启动迁移也需要 litellm 库的完整权限。
# - 对运行中的部署降权属于数据库权限变更，须单独决策并配套脚本改造与
#   存量数据迁移，不在本初始化脚本范围内。
#
# 安全注记：这意味着库内凭证泄漏或 SQL 注入拿到的是超级用户权限（可跨库、
# CREATE DATABASE），会放大 SQL 相关缺陷的爆炸半径。若未来要做最小权限
# （另建无 superuser 的应用角色、只授 litellm 库权限），需作为独立变更评估。
echo "db-init: litellm_app role ready (POSTGRES_USER; superuser by design, see comments)"
