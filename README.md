# Duck-Manager

適用於 Linux 作業系統的 **DuckDNS DDNS** 菜單化管理腳本，輕量純 Bash 實現，零額外運行時依賴，支持多規則管理、極速 IP 變化檢測、失敗自動快速重試以及一鍵切換「只同步 IPv4」。

## 核心特性

- **極簡創建規則**：新增規則時只需粘貼 DuckDNS 域名（支持 `myhome`、`myhome.duckdns.org`、`https://myhome.duckdns.org` 或逗號分隔多域名）與 Token，即刻自動測試並啟動後台同步。
- **只同步 IPv4 選項**：支持「只同步 IPv4」「自動雙棧 (IPv4+IPv6)」「只同步 IPv6」，支持創建時指定、單條規則切換或一鍵全局切換；只同步 IPv4 模式會自動跳過 IPv6 檢測並清空 DuckDNS 雲端殘留的 AAAA 記錄。
- **默認極短輪詢間隔**：默認每 **10 秒**檢測一次公網 IP（可自由調整，最低支持 **5 秒**）。採用「智能變化檢測 + 定時保活」策略——IP 一旦變化秒級推送至 DuckDNS，IP 未變化時每 5 分鐘保活確認一次（也可設為 `0` 每次直連推送），兼顧極速響應與防限流。
- **失敗自動快速重試 (默認開啟)**：網絡波動、撥號重連或接口超時後，自動以 `2s → 4s → 6s → ...`（上限 10 秒）快速退避重試，斷網恢復後秒級完成同步。
- **完整規則管理**：支持查看實時狀態面板、編輯域名/Token/間隔/IP 模式、單條或全部一鍵暫停/恢復、單條刪除或一鍵清除全部規則（可選同時清除雲端解析）、手動強制同步、掃描並導入系統現有 DuckDNS crontab 腳本。
- **全環境兼容與安全設計**：自動適配 `systemd`（開機自啟、崩潰自動拉起）與非 `systemd` 環境（Docker / Alpine / OpenRC + Cron 守護）；同時支持 `curl` 與 `wget`；Token 配置文件採用 `600` 權限存儲，且通過標準輸入傳遞請求 URL，不在 `ps` 進程列表中洩露 Token。

---

## 快速安裝 (wget)

### 方式一：一鍵安裝並打開菜單（推薦）

```bash
wget -qO- https://raw.githubusercontent.com/YuanquYuefu/Duck-Manager/main/install.sh | sudo bash
```

### 方式二：下載安裝腳本後執行

```bash
wget -O install.sh https://raw.githubusercontent.com/YuanquYuefu/Duck-Manager/main/install.sh && sudo bash install.sh
```

### 方式三：直接下載單文件主腳本運行

```bash
wget -O duck-manager.sh https://raw.githubusercontent.com/YuanquYuefu/Duck-Manager/main/duck-manager.sh && chmod +x duck-manager.sh && sudo ./duck-manager.sh
```

安裝完成後，隨時輸入以下任一命令打開交互式菜單：

```bash
sudo duck-manager
# 或
sudo duckdns
```

---

## 菜單功能一覽

| 選項 | 功能說明 |
| :---: | :--- |
| `[1]` | 創建新規則（只需粘貼域名和 Token，回車使用默認模式或輸入 `2`/`4` 只同步 IPv4） |
| `[2]` | 管理現有規則（查看詳情、立即強制同步、編輯配置、切換 IP 模式、查看日誌、刪除） |
| `[3]` | 暫停 / 恢復規則（支持單條切換或全部一鍵暫停/恢復） |
| `[4]` | 設置輪詢間隔（默認 10 秒，最低 5 秒，支持 `5` / `10s` / `1m` 等格式及保活間隔配置） |
| `[5]` | 設置 IP 同步模式（一鍵全部切換為「只同步 IPv4」、自動雙棧或只同步 IPv6） |
| `[6]` | 清除規則（刪除指定規則或一鍵清除全部規則，可選同時清空 DuckDNS 雲端記錄） |
| `[7]` | 立即同步全部啟用規則 |
| `[8]` | 查看運行日誌與後台服務狀態（支持實時追蹤日誌、啟停與重啟服務） |
| `[9]` | 掃描並導入系統現有 crontab / 腳本中的 DuckDNS 規則 |
| `[10]` | 進階設置（快速重試參數、公網 IPv4/IPv6 探測診斷、在線更新、完整卸載） |

---

## 常用命令行子命令

除交互式菜單外，也可直接通過 CLI 調用：

```bash
duck-manager --status              # 查看所有規則與服務狀態
duck-manager --sync-all            # 立即強制同步全部規則
duck-manager --sync-rule <規則ID>   # 立即強制同步指定規則
duck-manager --update              # 從 GitHub 在線更新
duck-manager --uninstall           # 卸載 Duck-Manager
duck-manager --help                # 查看完整幫助
```

## 文件路徑說明 (root 模式)

- 主程序：`/usr/local/bin/duck-manager`
- 全局配置：`/etc/duck-manager/config.conf`
- 規則配置：`/etc/duck-manager/rules/<規則ID>.conf`（權限 `600`）
- 規則獨立腳本：`/etc/duck-manager/scripts/<規則ID>.sh`
- 運行狀態：`/var/lib/duck-manager/state/<規則ID>.state`
- 運行日誌：`/var/log/duck-manager/`（自動輪轉，防止佔滿磁盤）
- Systemd 服務：`/etc/systemd/system/duck-manager.service`
