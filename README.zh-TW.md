# Arc Is Not DEAD

適用 Arc 版本：1.178.2 (the latest and the last ver :( )
> only for macOS

![](resource/demo.gif)

這個腳本解決了 Arc 停止維護導致無法打開的問題，並讓帳號登入且能夠使用 tab sync 直到 The Browser Company 關閉伺服器 (需有 `refreshToken`)

## 使用方式

有 refresh token（可以同步分頁）：

```sh
cp .env.example .env   # 把 token 填進 ARC_REFRESH_TOKEN=
./revive.sh setup
```

沒有 `refreshToken`（可以開啟瀏覽器，但是不會登入帳號 (沒有 tab sync)）：

```sh
./revive.sh local
```

所有指令：

```
./revive.sh <command>

  setup     關閉停運畫面與橫幅，用 .env 裡的 token 恢復登入與同步
  local     沒有 token 時，用本機身分開啟 Arc；只需執行一次
  status    顯示目前狀態，不會更動任何東西
  backup    備份 Arc 資料（要先結束 Arc）
  undo      恢復停運設定，並移除本機身分
```

## 怎麼拿 refresh token

要求：**需有仍然登入 Arc 的裝置**

原理：Arc 的短期 token 過期時，會用 `refreshToken` 換一個新的。把系統時間調快，就能讓 Arc 提早送出這個請求。

1. 開啟抓包工具
2. 關閉 Wi-Fi
3. 到「設定 → 一般 → 日期與時間」，關閉自動設定時間，把時間調快 1–2 小時
4. 開啟 Wi-Fi，再開啟 Arc
5. 在抓包工具中找到這個請求：

   ```
   POST https://securetoken.googleapis.com/v1/token?key=...
   ```

6. 打開它的 request body，複製 `refreshToken` 的值（不含引號；網址裡的 `key` 不是 token）：

   ![request body 中的 refreshToken](/resource/tk.png)

7. 填入 `.env`：

   ```sh
   ARC_REFRESH_TOKEN=你的 refreshToken
   ```

8. 把日期與時間改回自動設定

