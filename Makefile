# Makefile — local-llm-gateway 统一运维入口
# 所有目标幂等、可重复执行；脚本位于 scripts/，不依赖当前目录。
SHELL := /bin/bash
DIR := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))
S := $(DIR)scripts

.PHONY: bootstrap configure-tunnel configure-funnel start stop restart status health logs diagnose test \
test-long-context test-timeout test-revoke-key key-create key-list key-revoke backup restore verify-backup \
        update-check update rollback uninstall preflight \
        voice-install voice-uninstall voice-status

bootstrap: ## 一键初始化及部署（生成密钥、启动 db+litellm+llmgw-proxy）
	@$(S)/bootstrap.sh

configure-tunnel: ## 配置 Cloudflare Named Tunnel（可替换方案，需域名）
	@$(S)/configure-tunnel.sh

configure-funnel: ## 配置 Tailscale Funnel 零成本公网入口（P3 首选，需 root+账号）
	@$(S)/configure-funnel.sh

start: ## 启动服务
	@$(S)/start.sh start

stop: ## 停止服务
	@$(S)/start.sh stop

restart: ## 重启服务
	@$(S)/start.sh restart

status: ## 查看全部服务状态
	@$(S)/status.sh

health: ## 执行一次健康检查（传播退出码：0=健康，非0=异常）
	@$(S)/healthcheck.sh; rc=$$?; \
	if [ $$rc -eq 0 ]; then echo "HEALTHY"; else echo "UNHEALTHY (exit $$rc)"; fi; \
	exit $$rc

logs: ## 跟踪运行日志（Ctrl-C 退出）
	@cd $(DIR) && docker compose -f compose.yaml logs -f --tail 100

diagnose: ## 自动故障诊断（只读）
	@$(S)/diagnose.sh

preflight: ## 环境检查并刷新报告
	@$(S)/preflight.sh

test: ## 基础回归测试（鉴权/模型列表/非流式）
	@$(DIR)tests/run-all.sh basic

test-long-context: ## 长上下文测试（高资源消耗，需授权）
	@$(DIR)tests/run-all.sh longcontext

test-timeout: ## 公网入口超时/SSE 保活测试（需 TUNNEL_TEST_BASE，mock 不耗 GPU）
	@$(DIR)tests/run-all.sh timeout

test-revoke-key: ## key 撤销/创建安全回归（issue #12；临时库隔离，不碰生产数据）
	@$(DIR)tests/test-revoke-key.sh

key-create: ## 创建 API Key（交互式：make key-create；全可自定义，0=无限制）
	@$(S)/create-key.sh

key-list: ## 查看密钥元数据
	@$(S)/list-keys.sh

key-revoke: ## 撤销并删除 API Key（按别名或 token hash 前缀；make key-revoke KEY=<别名>）
	@if [ -z "$(KEY)" ]; then \
		read -r -p "要撤销的 Key 别名或 token hash 前缀（>=16 位 hex）: " k; \
	else \
		k="$(KEY)"; \
	fi; \
	[ -n "$$k" ] || { echo "ERROR: 未提供 KEY（用法: make key-revoke KEY=dsh-local）"; exit 1; }; \
	$(S)/revoke-key.sh "$$k"

backup: ## 手动备份数据库+配置
	@$(S)/backup.sh

verify-backup: ## 验证最近备份可恢复（不动生产库）
	@f=$$(ls -t $(DIR)backups/llmgw-backup-*.tar.gz 2>/dev/null | head -1); \
	[ -n "$$f" ] && $(S)/restore.sh "$$f" --verify-only || (echo "no backup found"; exit 1)

restore: ## 从备份恢复（make restore FILE=backups/xxx.tar.gz）
	@$(S)/restore.sh "$(FILE)" --verify-only
	@echo "验证通过后如需覆盖生产库: $(S)/restore.sh $(FILE) --force"

update-check: ## 检查新版本（只检查不升级）
	@$(S)/update-check.sh

update: ## 受控升级（make update img=ghcr.io/berriai/litellm tag=main-v1.115.0）
	@$(S)/update.sh "$(img):$(tag)" 2>/dev/null || $(S)/update.sh "$(img)=$(tag)"

rollback: ## 回滚到上次升级前版本
	@$(S)/rollback.sh

uninstall: ## 卸载（容器；数据卷需二次确认）
	@$(S)/uninstall.sh

voice-install: ## 安装 ASR/TTS 为 systemd 服务（崩溃自启+开机自启）
	@$(S)/voice-systemd-install.sh

voice-uninstall: ## 卸载 ASR/TTS systemd 服务
	@$(S)/voice-systemd-uninstall.sh

voice-status: ## 查看语音服务状态
	@systemctl --user status voice-asr.service voice-tts.service --no-pager 2>/dev/null | grep -E 'Active:|Main PID|voice-' || echo "(语音服务未安装)"
	@echo "--- 健康检查 ---"
	@curl -sf --max-time 3 http://127.0.0.1:8000/openapi.json >/dev/null 2>&1 && echo "ASR:8000 OK" || echo "ASR:8000 未就绪"
	@curl -sf --max-time 3 http://127.0.0.1:8010/health >/dev/null 2>&1 && echo "TTS:8010 OK" || echo "TTS:8010 未就绪"

help: ## 显示本帮助
	@grep -E '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*## "}{printf "  %-18s %s\n",$$1,$$2}'