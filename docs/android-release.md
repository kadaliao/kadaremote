# Android 版的签名和发版

Android 版不上应用商店，发版就是把签好名的 APK 和 Mac 版放在同一个 GitHub Release 里。

## 签名密钥

每一版都要用同一把密钥签名，手机才允许直接覆盖升级。密钥丢了，用户只能卸载重装，配对过的电脑也要重新配对，
所以**不要换密钥，也不要弄丢**。

- 密钥文件：`~/keys/kadaremote.jks`（别名 `kadaremote`，RSA 4096，有效到 2126 年）
- 密码：在 macOS 钥匙串里，名称是「KadaRemote Android 签名密钥密码」（服务名 `kadaremote-android-keystore`）
- 证书 SHA-256 指纹：`cc22f9f9b7195c2734fa42b8231316fe0081deb7650141ca95888be9a6ef5da2`

密钥文件和密码要另外备份一份，比如存进密码管理器。

`Apps/Android/keystore.properties` 告诉 Gradle 用哪把密钥，它在 `.gitignore` 里，不会提交。换了电脑或重新克隆后，
把密钥文件放回 `~/keys/`，再用钥匙串里的密码重建它：

```sh
p="$(security find-generic-password -s kadaremote-android-keystore -w)"
(umask 077; printf 'storeFile=%s\nstorePassword=%s\nkeyAlias=kadaremote\nkeyPassword=%s\n' \
  "$HOME/keys/kadaremote.jks" "$p" "$p" > Apps/Android/keystore.properties)
```

没有这个文件时，`make android` 用本机的调试密钥签名，只适合自己装着用。装过调试签名的包，要先卸载才能装正式的。

## 每次发版

版本号和 Mac、iPhone 版共用 `project.yml` 里的 `MARKETING_VERSION` 和 `CURRENT_PROJECT_VERSION`。
后一个每版都要加大，否则手机不让覆盖安装。

1. 测试并构建：`make android-test && make android`
2. 确认是上面那把密钥签的，指纹要对得上：

   ```sh
   $ANDROID_HOME/build-tools/<版本>/apksigner verify --print-certs build/KadaRemote.apk | grep SHA-256
   ```

3. 在真机上覆盖安装旧版，确认配对过的电脑还在，进一次桌面。
4. 跑完 `make release` 后，把 APK 放进去，一起写进校验和：

   ```sh
   v=0.4.2
   cp build/KadaRemote.apk build/release/KadaRemote-$v.apk
   (cd build/release && shasum -a 256 KadaRemote-$v.apk >> SHA256SUMS)
   ```
