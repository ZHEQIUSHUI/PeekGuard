# PeekGuard

轻量的 macOS 菜单栏防窥工具：有人盯着你的屏幕时，自动锁屏、隐藏或遮挡指定应用。人脸识别全部在本机完成。

## 功能

- **判定**：画面中间的大脸视为本人；其他人先看是否朝向屏幕，再做人脸识别，连续命中几次才触发
- **名单**：每个人可设为「触发」或「不触发」，没登记过的陌生人触不触发也可以选（黑名单、白名单都能用）
- **动作**：锁屏 / 隐藏指定应用 / 给指定应用窗口盖毛玻璃或纯色；人走后自动恢复（锁屏除外）
- **省电**：每隔几秒才开一次摄像头拍一帧（间隔可调），发现可疑人脸时临时加快；内置耗电统计
- **随时关闭**：全局快捷键 ⌃⌥⌘P，或暂停 30 分钟 / 1 小时 / 到明天；锁屏、合盖、摄像头被会议软件占用时自动停
- **只在办公室运行**：按定位范围和/或办公室网络判断，离开自动停止
- **触发记录**：带抓拍图；在记录里点某张脸就能把这个人登记进名单

## 下载

每次推送到 main 都会自动构建，固定下载地址：

https://github.com/ZHEQIUSHUI/PeekGuard/releases/latest/download/PeekGuard.zip

仅支持 Apple Silicon、macOS 14+。应用是临时签名，解压后首次打开前先执行：

```bash
xattr -dr com.apple.quarantine PeekGuard.app
```

Release 包内含 InsightFace MobileFaceNet 模型，仅限非商业用途。

## 构建

需要 macOS 14+、Apple Silicon、Xcode 命令行工具。

### 1. 准备人脸识别模型

用的是 [InsightFace](https://github.com/deepinsight/insightface) 的 MobileFaceNet（`w600k_mbf.onnx`，在 `buffalo_s` 模型包里）。该模型的许可只允许非商业研究用途，所以本仓库不附带模型文件，请自行下载、转换：

```bash
curl -LO https://github.com/deepinsight/insightface/releases/download/v0.7/buffalo_s.zip
unzip -o buffalo_s.zip w600k_mbf.onnx
python3 -m venv venv && ./venv/bin/pip install torch coremltools onnx onnx2torch onnxruntime
./venv/bin/python tools/convert_facenet.py w600k_mbf.onnx Resources/FaceNet.mlpackage
```

转换可以在 Linux 或 macOS 上做。

### 2. 编译

```bash
./build.sh          # 生成 build/PeekGuard.app（临时签名）
```

临时签名的应用每次重新编译后，系统会要求重新授权摄像头和定位。

### 自检

```bash
build/PeekGuard.app/Contents/MacOS/PeekGuard --analyze /tmp/out photo1.jpg photo2.jpg
```

打印检测到的人脸、角度、两两相似度和耗时，对齐后的人脸存到输出目录。

功耗压测（配合 `sudo powermetrics --samplers cpu_power,gpu_power,ane_power`）：

```bash
build/PeekGuard.app/Contents/MacOS/PeekGuard --bench 60 3 photo.jpg   # 60 秒内每 3 秒分析一次；间隔 0 为连续跑
```

M5 MacBook Air 实测（不含摄像头硬件本身）：一次分析单人约 7 ms / 7 mJ，6 人约 15 ms / 15 mJ；每 3 秒一次平均只增加约 2–5 mW。

## 使用

1. 打开应用，允许摄像头权限
2. 设置 → 人员 → 「登记我自己」（坐在平时的位置正对摄像头）
3. 菜单栏 → 「检测预览」，看自己的脸占画面多高，在「判定」页调整本人范围
4. 在「动作」页选择要隐藏或遮挡的应用，可以先点「测试」看效果

数据保存在 `~/Library/Application Support/PeekGuard/`，只在本机。

## 许可

代码采用 MIT 许可（见 `LICENSE`）。Release 包内附带的 InsightFace 人脸识别模型仅限非商业用途，详见 `THIRD_PARTY_NOTICES.md`。
