# remote/

远程 Linux 端（下一阶段实现）的占位目录。

约定接口：

- `127.0.0.1:2222` → 本地 Windows OpenSSH Server，用于回连执行 `local/run-task.ps1`
- `127.0.0.1:9222` → 本地 Chrome CDP，用于控制独显浏览器
- 远程项目目录与本地项目目录由 Mutagen 双向同步
- 本地 Vite 监听 `127.0.0.1:5173`，由本地 Chrome 直接访问

远程端 Skill 应优先使用 `run-task.ps1 -Task <name>`；只有确实需要临时命令时才使用 `-CommandBase64`。
