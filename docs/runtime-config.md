# 运行时配置（runtime.json）

仓库根目录的 `runtime.json` 是线上可改的运行时开关，改完推到 `master` 即可生效，
不需要重新发版。

```json
{
  "playback": { "channel": "" },
  "signer": { "url": "", "token": "", "scope": "playback" }
}
```

## playback.channel

取址通道的服务端放行随时段变化，某条通道能用、另一条全空的情况反复出现过，
所以通道不写死在客户端。

| 取值 | 行为 |
|---|---|
| `""`（默认） | 依次尝试 v5 → video_tab → legacy |
| `v5` | 只用 v5 通道 |
| `video_tab` | 只用 video_tab 通道 |
| `legacy` | 只用旧播放接口 |

无法识别的取值按 `""` 处理——配置写错时宁可回退，也不要一集都播不了。

## signer：签名服务

`signer.url` 填签名服务地址（例如 `http://192.168.1.10:19830`）后，带签名的请求改由
该服务出签名，SDK 内置签名不再使用。签名服务按自身项目的说明启动即可。

`signer.token` 只在服务端开启了鉴权时填写；留空表示不带 token。

`signer.scope` 决定哪些请求交给签名服务：

| 取值 | 行为 |
|---|---|
| `playback`（默认） | 只签播放取址，其余走内置签名 |
| `all` | 所有带签名的请求都交给签名服务 |

内置签名对目录、详情、弹幕仍然够用，只签播放能把签名量压到三成左右；哪天目录接口
也开始被卡，把 scope 改成 `all` 即可，不用发版。

安装包里另有一份内置的默认签名服务地址，用于配置一次都没拉到的情况（新装且镜像不可达），
此时仍走签名服务；网络配置只作为覆盖项。

签名服务不可用（连不上、返回错误）时，本次会话自动降级回 SDK 内置签名，避免整个应用
播不了；「设置 → 存储与缓存 → 刷新运行时配置」可恢复。签名服务在客户端创建时读一次，
改完配置需要点一下刷新。

## 读取方式

`RuntimeConfig.load()` 在 `main()` 里非阻塞执行，按镜像链依次尝试：

1. `https://xget.xi-xu.me/gh/<owner>/<repo>/raw/master/runtime.json`
2. `https://cdn.jsdelivr.net/gh/<owner>/<repo>@master/runtime.json`
3. `https://fastly.jsdelivr.net/gh/<owner>/<repo>@master/runtime.json`
4. `https://raw.githubusercontent.com/<owner>/<repo>/master/runtime.json`

成功读到后写进 SharedPreferences 并缓存 6 小时；缓存未过期不再请求。所有镜像都失败
时沿用上一次缓存，没有缓存就是默认回退链——配置拿不到不影响启动。

## 生效时机

- 冷启动：先应用缓存，再决定是否刷新；开关改动最迟在一个缓存周期（6 小时）后生效。
- 已解析过的分集仍用本地缓存地址，不受开关影响；只有新的取址请求走新通道。

## 边界

开关只决定「向哪个通道要地址」，不改变签名方式，也绕不过服务端的放行策略。
服务端整轮拒绝匿名取址时，各通道都会返回空结果，这与开关无关。
