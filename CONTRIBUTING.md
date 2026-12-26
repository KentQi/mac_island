# 贡献指南 / Contributing

## 中文

感谢你愿意改进 Mac Island。

### 提交 Issue

请附上：

- macOS 版本、Mac 型号
- 使用的播放器 / 蓝牙设备
- 复现步骤
- 截图或录屏（注意遮挡隐私）

### 提交 Pull Request

1. Fork 本仓库并从 `main` 创建分支。
2. 保持原生 Swift / AppKit / SwiftUI，不引入不必要的依赖。
3. 不要提交 `dist/`、`.dmg`、`.zip` 或本地构建产物。
4. 如果修改了第三方组件，请保留原始许可证。
5. 在 Pull Request 中说明修改内容、测试环境和已知限制。

### 检查与构建

仓库脚本使用 Bash 编写，请通过 `bash` 显式调用。Python 3、pytest 和 pytest-xdist 仅是测试期依赖，不是构建或运行 Mac Island 的依赖。

```bash
# 静态检查、双架构 Swift 5 类型检查与单元测试
bash scripts/check.sh
bash scripts/check-swift6.sh

# Python 脚本测试（pytest + pytest-xdist）
python3 -m pytest -p no:cacheprovider -n auto

# 只构建当前架构
bash ./build.sh

# 生成并校验双架构 DMG / ZIP
make dmg
```

## English

Thanks for improving Mac Island.

### Issues

Please include:

- macOS version and Mac model
- Player / Bluetooth device
- Steps to reproduce
- Screenshot or screen recording (hide private data)

### Pull requests

1. Fork the repository and create a branch from `main`.
2. Keep it native Swift / AppKit / SwiftUI; avoid unnecessary dependencies.
3. Do not commit `dist/`, `.dmg`, `.zip`, or local build artifacts.
4. Preserve the original licenses of third-party components.
5. Describe the change, test environment, and known limitations in the PR.

### Checks and build

The repository scripts are written for Bash; invoke them explicitly with `bash`. Python 3, pytest, and pytest-xdist are test-only dependencies, not requirements for building or running Mac Island.

```bash
# Static checks, dual-architecture Swift 5 typecheck, and unit tests
bash scripts/check.sh
bash scripts/check-swift6.sh

# Python script tests (pytest + pytest-xdist)
python3 -m pytest -p no:cacheprovider -n auto

# Build the current architecture only
bash ./build.sh

# Build and verify both DMG and ZIP archives
make dmg
```

By contributing, you agree that your original code is licensed under the MIT License.
