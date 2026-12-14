param([string[]]$Path)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::InputEncoding = [System.Text.Encoding]::UTF8
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Security.Cryptography;
using System.Threading.Tasks;
using System.Threading;
public class HashItem {
 public string Path, Hash, Error; public long Size, Read; public long Stamp; public int Done;
}
public static class HashWorker {
 public static ManualResetEventSlim Gate = new ManualResetEventSlim(true);
 public static Task Start(HashItem[] items, string algorithm, int workers) {
 Gate.Set();
 return Task.Factory.StartNew(() => Parallel.ForEach(items, new ParallelOptions { MaxDegreeOfParallelism = workers }, item => {
 try {
 using(var stream = new FileStream(item.Path, FileMode.Open, FileAccess.Read, FileShare.Read))
 using(var hash = HashAlgorithm.Create(algorithm)) {
 if(stream.Length != item.Size || File.GetLastWriteTimeUtc(item.Path).Ticks != item.Stamp) throw new IOException("文件已发生变化");
 byte[] buffer = new byte[1024*1024]; int n;
 while(true) { Gate.Wait(); n=stream.Read(buffer,0,buffer.Length); if(n==0) break; hash.TransformBlock(buffer,0,n,buffer,0); Interlocked.Add(ref item.Read,n); }
 hash.TransformFinalBlock(new byte[0],0,0); item.Hash=BitConverter.ToString(hash.Hash).Replace("-", "").ToLowerInvariant();
 }
 } catch(Exception e) { item.Error=e.Message; } finally { Interlocked.Exchange(ref item.Done,1); }
 }));
 }
}
'@
function Bar([double]$p) { $p=[Math]::Min(100,[Math]::Max(0,$p)); $n=[int][Math]::Floor($p/5); '['+('#'*$n)+('-'*(20-$n))+'] '+('{0,6:F1}%' -f $p) }
function Draw($items,$total,$watch) {
 $done=0; $read=0L; $resolved=0L
 foreach($i in $items){$read+=$i.Read; if($i.Done){$done++;$resolved+=$i.Size}else{$resolved+=$i.Read}}
 $p=if($total -gt 0){100.0*$resolved/$total}else{100.0*$done/$items.Count}
 Clear-Host
 Write-Host (' HashRename TUI | '+$(if([HashWorker]::Gate.IsSet){'正在计算哈希'}else{'已暂停'})) -ForegroundColor Cyan
 Write-Host ' 空格键 / P：暂停或恢复'
 Write-Host (' 总体进度  '+(Bar (10+0.8*$p)))
 Write-Host (' 扫描进度  '+(Bar 100))
 Write-Host (' 哈希进度  '+(Bar $p))
 Write-Host (' 重命名    '+(Bar 0))
 Write-Host (' 文件：{0}/{1} | 已读取：{2:F1} MiB | {3:F1} MiB/s' -f $done,$items.Count,($read/1MB),($read/1MB/[Math]::Max(.1,$watch.Elapsed.TotalSeconds)))
 $active=@($items | Where-Object {$_.Done -eq 0 -and $_.Read -gt 0} | Select-Object -First 12)
 foreach($i in $active){$pct=if($i.Size){100.0*$i.Read/$i.Size}else{0}; Write-Host ((Bar $pct)+' '+[IO.Path]::GetFileName($i.Path))}
}

$history=Join-Path $env:LOCALAPPDATA 'HashRenameTUI\History'
[IO.Directory]::CreateDirectory($history) | Out-Null
function Menu([string]$title,[string[]]$options) {
 $selected=0
 while($true){
  Clear-Host; Write-Host $title -ForegroundColor Cyan
  Write-Host '↑/↓：选择 | Enter：确认 | Esc：返回'
  for($j=0;$j -lt $options.Count;$j++){if($j -eq $selected){Write-Host (' > '+$options[$j]) -ForegroundColor Black -BackgroundColor Cyan}else{Write-Host ('   '+$options[$j])}}
  switch([Console]::ReadKey($true).Key){
   UpArrow {$selected=($selected+$options.Count-1)%$options.Count}
   DownArrow {$selected=($selected+1)%$options.Count}
   Enter {return $selected}
   Escape {return -1}
  }
 }
}
function Pause-Key {
 while([Console]::KeyAvailable){$k=[Console]::ReadKey($true).Key;if($k -eq 'Spacebar' -or $k -eq 'P'){if([HashWorker]::Gate.IsSet){[HashWorker]::Gate.Reset()}else{[HashWorker]::Gate.Set()}}}
}
function Rename-Pause {
 Pause-Key
 while(![HashWorker]::Gate.IsSet){Write-Host '已暂停，按空格键或 P 键恢复'; Start-Sleep -Milliseconds 300; Pause-Key}
}
function Undo-Batch {
 $batches=@(Get-ChildItem -LiteralPath $history -Filter '*.jsonl' -File | Sort-Object Name -Descending)
 if(!$batches.Count){Read-Host '没有历史记录，按回车返回';return}
 $choice=Menu '选择要撤销的批次' @($batches | ForEach-Object {$_.BaseName})
 if($choice -lt 0){return}
 $records=@(Get-Content -LiteralPath $batches[$choice].FullName -Encoding UTF8 | ForEach-Object {try{ConvertFrom-Json -InputObject $_}catch{Write-Warning '已跳过无效历史记录'}})
 if((Read-Host '输入 YES 确认恢复原文件名') -cne 'YES'){return}
 $ok=0;$skip=0;$fail=0;[HashWorker]::Gate.Set()
 for($j=$records.Count-1;$j -ge 0;$j--){
  Rename-Pause; $r=$records[$j]
  try{
   if([IO.File]::Exists($r.Old) -or ![IO.File]::Exists($r.New)){$skip++;continue}
   $actual=(Get-FileHash -LiteralPath $r.New -Algorithm $r.Algorithm).Hash
   if($actual -ne $r.Hash){throw '文件内容已变化，拒绝撤销'}
   [IO.File]::Move($r.New,$r.Old);$ok++
  }catch{$fail++;Write-Warning $_.Exception.Message}
  finally{Write-Progress -Activity '撤销进度（空格键/P 暂停）' -PercentComplete (100*($records.Count-$j)/[Math]::Max(1,$records.Count))}
 }
 Write-Progress -Activity '撤销进度（空格键/P 暂停）' -Completed
 Read-Host "已恢复 $ok | 跳过 $skip | 失败 $fail。按回车返回"
}
while($true){
 $main=Menu 'HashRename TUI V3 中文版' @('文件哈希重命名','撤销历史批次','退出程序')
 if($main -lt 0 -or $main -eq 2){break};if($main -eq 1){Undo-Batch;continue}
 $algorithms=@('MD5','SHA1','SHA256','SHA384','SHA512');$a=Menu '选择哈希算法' $algorithms;if($a -lt 0){continue};$alg=$algorithms[$a]
 $w=Read-Host '并行线程数 [默认 4]'; if(!$w){$w='4'}; $workers=0; if(![int]::TryParse($w,[ref]$workers) -or $workers -lt 1 -or $workers -gt 32){Write-Host '请输入 1～32'; Read-Host '按回车继续';continue}
 $recursive=(Read-Host '包含子文件夹？[y/N，默认否]') -eq 'y'
 $paths=@(); if($Path){$paths=$Path;$Path=$null}else{Write-Host '每行粘贴或拖入一个文件或文件夹路径，空行开始扫描。';while($true){$s=Read-Host '路径';if(!$s){break};$paths+=$s.Trim().Trim('"').Trim("'")}}
 $files=New-Object 'System.Collections.Generic.Dictionary[string,HashItem]' ([StringComparer]::OrdinalIgnoreCase)
 foreach($p in $paths){try{$entry=Get-Item -LiteralPath $p -Force; if($entry.PSIsContainer){$list=Get-ChildItem -LiteralPath $entry.FullName -File -Recurse:$recursive -ErrorAction Continue}else{$list=@($entry)};foreach($f in $list){if($f.Attributes -band [IO.FileAttributes]::ReparsePoint){continue};if(!$files.ContainsKey($f.FullName)){$i=New-Object HashItem;$i.Path=$f.FullName;$i.Size=$f.Length;$i.Stamp=$f.LastWriteTimeUtc.Ticks;$files.Add($i.Path,$i)}};Write-Host ('正在扫描：'+$files.Count+' 个文件已发现')}catch{Write-Warning $_.Exception.Message}}
 if(!$files.Count){Read-Host '未找到文件，按回车继续';continue}
 [HashItem[]]$items=@($files.Values);$total=0L;foreach($i in $items){$total+=$i.Size}
 $watch=[Diagnostics.Stopwatch]::StartNew();$task=[HashWorker]::Start($items,$alg,$workers);while(!$task.IsCompleted){Pause-Key;Draw $items $total $watch;Start-Sleep -Milliseconds 200};$task.GetAwaiter().GetResult();[HashWorker]::Gate.Set();Draw $items $total $watch
 $plans=@(foreach($i in $items){if($i.Error){Write-Warning ($i.Path+': '+$i.Error);continue};$target=[IO.Path]::Combine([IO.Path]::GetDirectoryName($i.Path),$i.Hash+[IO.Path]::GetExtension($i.Path));[pscustomobject]@{Item=$i;Target=$target}})
 Write-Host '重命名预览（前 30 项）：' -ForegroundColor Cyan; $plans | Select-Object -First 30 | ForEach-Object {Write-Host ($_.Item.Path+' -> '+[IO.Path]::GetFileName($_.Target))}
 if((Read-Host ('共有 {0} 个候选文件，输入 YES 确认重命名' -f $plans.Count)) -cne 'YES'){continue}
 $ok=0;$skip=0;$fail=$items.Count-$plans.Count;$n=0
 $journal=Join-Path $history ((Get-Date -Format "yyyyMMdd-HHmmss-fff")+"-"+[guid]::NewGuid().ToString("N")+".jsonl")
 Write-Host "空格键/P：在文件之间暂停或恢复"
 foreach($plan in $plans){Rename-Pause;$i=$plan.Item;try{if([string]::Equals($i.Path,$plan.Target,[StringComparison]::OrdinalIgnoreCase) -or [IO.File]::Exists($plan.Target)){$skip++}else{$f=Get-Item -LiteralPath $i.Path;if($f.Length -ne $i.Size -or $f.LastWriteTimeUtc.Ticks -ne $i.Stamp){throw '哈希计算后文件已发生变化'};$record=[pscustomobject]@{Old=$i.Path;New=$plan.Target;Hash=$i.Hash;Algorithm=$alg}
 [IO.File]::Move($i.Path,$plan.Target)
 try{[IO.File]::AppendAllText($journal,((ConvertTo-Json -InputObject $record -Compress)+[Environment]::NewLine),(New-Object System.Text.UTF8Encoding($false)))}catch{try{[IO.File]::Move($plan.Target,$i.Path)}catch{Write-Warning ('历史记录写入及回滚失败：'+$plan.Target)};throw};$ok++}}catch{$fail++;Write-Warning ($i.Path+': '+$_.Exception.Message)};$n++;$pct=100.0*$n/[Math]::Max(1,$plans.Count);Write-Progress -Activity '总体进度' -Status (Bar (90+.1*$pct)) -PercentComplete (90+.1*$pct) -Id 1;Write-Progress -Activity '重命名进度' -Status (Bar $pct) -PercentComplete $pct -Id 2 -ParentId 1}
 Write-Progress -Activity '重命名进度' -Id 2 -Completed;Write-Progress -Activity '总体进度' -Id 1 -Completed;Write-Host "处理完成：重命名 $ok | 跳过 $skip | 失败 $fail" -ForegroundColor Green;Read-Host '按回车返回'
}
