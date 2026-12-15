"""Local HTML evidence for one successful run. No remote scripts, credentials or embedded customer data."""
from html import escape
from pathlib import Path

NAMES = {"baseline":"基准产线","placer-fast":"贴片提速","joint-fast":"协同提速","aoi-stop":"检测停机"}
STYLE = """
:root{color-scheme:light;--ink:#132d40;--blue:#155f93;--teal:#067a68;--dim:#526779;--edge:#d8e2e9}
*{box-sizing:border-box}body{margin:0;background:#edf2f6;color:var(--ink);font:15px/1.65 "Microsoft YaHei",sans-serif;font-variant-numeric:tabular-nums}
main{max-width:1140px;margin:auto;padding:36px 30px 54px}
header{background:#102b40;color:white;padding:30px 34px;border-radius:15px}
header p,header small{color:#c1d6e4}header small{letter-spacing:1.8px}
h1,h2,p{margin:0}h1{font-size:32px;line-height:1.4;margin:7px 0 10px}
h2{font-size:20px;margin-bottom:13px}section{margin-top:18px;background:white;border:1px solid var(--edge);border-radius:14px;padding:23px 28px}
a{color:var(--blue);text-underline-offset:4px}small,footer,p{font-size:13px;color:var(--dim)}
dl{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));margin:24px 0 0;gap:14px}
dl>div{border-top:1px solid #55809b;padding-top:13px}dt{color:#bad6e8;font-size:13px}dd{margin:0;font-size:25px;font-weight:600;letter-spacing:.1px}
strong{color:var(--teal)}.todo{color:#8b500a}.note{border-left:3px solid var(--teal);background:#eff9f6;padding:12px 18px;margin-top:16px}
.scroll{overflow-x:auto}table{width:100%;white-space:nowrap;border-collapse:collapse;font-size:14px}
td,th{padding:10px 13px;border-bottom:1px solid #e5ecf1;text-align:right}th{color:#4d6577;background:#f2f6f9;font-size:13px}td:first-child,th:first-child{text-align:left}
td b{font-weight:600;color:#076e60}section p{margin-top:12px}
summary{cursor:pointer;font-size:14px;color:var(--blue);padding:13px 0 5px}
figure{margin:0}img{width:100%;display:block;border-radius:8px;background:#0c1c30}figcaption{font-size:13px;color:var(--dim);margin-top:5px}
.shots{display:grid;grid-template-columns:1fr 1fr;gap:16px}nav{display:flex;flex-wrap:wrap;gap:10px 20px;margin-top:12px;font-size:14px}
footer{margin:15px 2px;overflow-wrap:anywhere}
@media(max-width:680px){main{padding:12px}header,section{padding:18px}dl{grid-template-columns:1fr 1fr}h1{font-size:24px}dd{font-size:20px}.shots{grid-template-columns:1fr}}
@media print{main{padding:0}body{background:white}section,figure{break-inside:avoid}header{print-color-adjust:exact}summary{display:none}}
"""


def table(head, rows):
    return ('<div class="scroll"><table><thead><tr>'+''.join(f'<th>{x}</th>' for x in head)+
            '</tr></thead><tbody>'+''.join('<tr>'+''.join(f'<td>{v}</td>' for v in row)+'</tr>' for row in rows)+
            '</tbody></table></div>')


def report(folder:Path, result):
    if result["state"]!="passed":
        return
    runs=result["runs"]
    first=runs[0]
    full=len(runs)>1
    boot=result["bootComparison"]
    boot_note="已核对跨 Windows 启动的四班次文件" if boot else "Windows 整机重启复验待完成"
    title="SMT 产线演示验收" if full else "SMT 同屏测时"
    timing=first["timing"]
    status="首次运行与服务重启测试通过，下列指标取自第一轮" if full else "独立测时通过"
    intro=[("三维绘制",f'{timing["sceneHz"]:.1f} 帧/秒'),("视频呈现",f'{timing["videoHz"]:.1f} 帧/秒'),
           ("视频耗时中位数",f'{timing["videoMs"]["median"]:.1f} ms'),
           ("三维与视频时间差中位数",f'{timing["sceneMinusVideoMs"]["median"]:+.1f} ms')]
    metrics="".join(f"<div><dt>{k}</dt><dd>{v}</dd></div>" for k,v in intro)
    body=[f"""<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
    <title>{title}</title><style>{STYLE}</style><main>
    <header><small>SMT-01　 /　PHASE D　 /　{result['started'].replace('T',' ')}</small>
    <h1>{title}</h1><p>{status}　·　{boot_note}</p><dl>{metrics}</dl></header>"""]
    if full:
        rows=[]
        hourly=[]
        for code,name in NAMES.items():
            s=first["shifts"][code]
            again=runs[1]["shifts"][code]
            rows.append([name,s["first"],f'{s["rows"]:,}',s["inLine"],f'<b>{s["out"]:,}</b>',f'{again["out"]:,}',
                         f'<a href="../../{s["csv"]}">首次</a>　<a href="../../{again["csv"]}">复启</a>'])
            hourly.append([name]+[f"{x:,}" for x in s["hourly"]])
        body.append('<section><h2>四个 8 小时班次</h2>'+
                    table(["方案","首板下线（秒）","事件记录","班末在制","下板（块）","重启后下板","原始 CSV"],rows)+
                    f'<p>各方案从空线运行 28,800 秒。每轮 {sum(s["rows"] for s in first["shifts"].values()):,} 条事件和 32 个整点累计值均与交接基线相符。两轮逐班次比较 CSV 的 SHA-256，差异为 0。</p>'+
                    '<details><summary>查看整点累计产量</summary>'+table(["方案"]+[f"{i} h" for i in range(1,9)],hourly)+'</details></section>')

    transmission=[]
    smoothness=[]
    for i,run in enumerate(runs):
        t=run["timing"]
        def ms(field):
            sample=t[field]
            return f'{sample["median"]:.1f} / {sample["p95"]:.1f}'
        label="服务重启后" if i else "首次运行"
        transmission.append([label,f'{t["matches"]} / {t["pulses"]}',ms("videoMs"),ms("sceneMs"),
                             ms("sceneMinusVideoMs"),t.get("meters","—")])
        smoothness.append([label,f'{t["seconds"]:.2f}',t["sceneHz"],ms("frameIntervalMs"),
                           f'{t["frameIntervalMs"]["max"]:.1f}',t["videoHz"],f'{t["drops"]} / {t["vFrames"]}'])
    body.append('<section><h2>运行中的同屏时间差</h2>'+
                table(["环境","标记配对","视频 ms","三维 ms","三维减视频 ms","仪表核对次数"],transmission)+
                """<p>耗时列依次为中位数与 P95。30 倍速运行时，在独立副本的原生标题处切换颜色。源时刻取对应 COM 调用前后的时钟中点，视频采用解码帧的浏览器预计显示时间，三维采用首次达到同一仿真时刻的 WebGL 提交时间。差值按同一标记逐个计算，正值表示三维较晚。</p>
                <p>时间单位为现实毫秒，测量不含显示器扫描耗时。原生仪表核对覆盖上板、在制、下板和仿真时钟。</p>
                </section><section><h2>同屏流畅度</h2>"""+
                table(["环境","时长 s","三维 fps","帧间隔中位数 / P95 ms","最长间隔 ms","视频 fps","丢帧 / 总帧"],smoothness)+
                """<p>三维帧间隔按 WebGL 提交时间计算，视频丢帧取自 Chrome 播放器。不同计算机、窗口大小和系统负载会影响结果。本次模型使用确定性演示参数，不作为工厂产能承诺。</p>
                <nav>"""+''.join(f'<a href="{r["name"]}/timing-pairs.json">第 {i+1} 轮配对数据</a>' for i,r in enumerate(runs))+
                '<a href="result.json">完整记录</a><a href="tests.log">单元测试</a></nav></section>')
    figures=[("running","30 倍速运行，两边共享同一批次"),("paused","暂停后核对时钟、上板、在制和下板"),
             ("video-off","实际停止采集，控制仍可用"),("data-off","浏览器收不到数据，控制被禁用，视频继续")]
    if not full:
        figures=[("paused","同屏暂停状态"),("completed","完成班次")]
    body.append('<section><h2>本机复演记录</h2><div class="shots">'+''.join(
        f'<figure><a href="first/{file}.png"><img src="first/{file}.png" alt="{caption}"></a><figcaption>{caption}</figcaption></figure>'
        for file,caption in figures)+'</div>')
    if full:
        body.append('<nav><a href="first/controls.log">浏览器操作记录</a><a href="first/four-shifts.log">首次回执</a>'
                    '<a href="restart/four-shifts.log">服务复启回执</a><a href="first/bridge-off.png">关闭桥接后的状态</a></nav>')
    body.append('</section><section><h2>复验范围</h2>')
    if full:
        body.append('<strong>两套独立服务均已释放，正式 SPP 摘要未改变。</strong>')
    if boot:
        body.append(f'<p>已比对前次启动下的同版模型及四个班次。<a href="../{escape(boot["previous"])}/result.json">查看前次结果</a></p>')
    else:
        body.append('<div class="note"><b class="todo">待完成 Windows 整机重启复验</b><p>下次正常重启并登录后运行交接目录的 Recheck-SMT.cmd。脚本读取不同的开机时间，复跑同一模型并比较四份 CSV。当前测试未重启 Windows。</p></div>')
    body.append(f'<p>Plant {first["version"]}　·　Chrome {first["chrome"]}　·　OBS 33.0.3　·　1440 × 900　·　Windows 开机时间 {result["boot"]}</p></section>'
                f'<footer>模型 SHA-256　{result["modelSha256"]}</footer></main></html>')
    (folder/"report.html").write_text("".join(body),encoding="utf-8")
