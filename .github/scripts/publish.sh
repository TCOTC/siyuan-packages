#!/usr/bin/env bash
#
# 构建并发布「检测阶段挑出来的包」，并把结果写成一张汇总表。
#
# 由 .github/workflows/publish.yml 在 ubuntu-latest 上调用；本地也能跑（Git bash / WSL / macOS），
# 用于验证构建与 zip 结构，不必等 CI。单独成文件的原因：这段逻辑有一百多行，
# 塞在 YAML 里既没法 lint 也没法直接执行。
#
# 环境变量（都由 workflow 注入，脚本本身不读任何仓库配置）：
#   PACKAGES            待发包清单，每行八列，制表符分隔：
#                       包目录 \t 包名 \t 版本 \t 目标仓库 \t 类型 \t 上一个版本（新包为空）\t 本包上一个发布点 \t 仓库内依赖目录
#                       第 7 列是「本包自己上次发布」的标签，只用来生成 release 正文
#                       （仓库级的上一个标签会把它之后本包的提交漏掉）；
#                       第 8 列是它 workspace 依赖的共享目录（libs/* / kit，空格分隔），
#                       与包目录一起构成正文的提交过滤路径。
#   EVENT               push | workflow_dispatch；只有 dispatch 才认下面的两个布尔值
#   INPUT_DRY_RUN       dispatch 下为 true 时只构建与校验，不调 gh
#   INPUT_FORCE         dispatch 下为 true 时允许覆盖目标仓库已存在的同版本 release
#   GH_TOKEN            跨仓库写用（workflow 里注入 PUBLISH_TOKEN）
#   GITHUB_STEP_SUMMARY 汇总表写这里；本地跑时不存在，改为打到 stdout
#
# 为什么是 bash 而不是 Node：这段逻辑已经在本仓 CI 上实跑验证过，重写成 Node
# 等于把三个已修好的坑（SIGPIPE / set -u unbound / mapfile）重新引入一遍。

set -uo pipefail

DRY_RUN="false"
if [ "$EVENT" = "workflow_dispatch" ] && [ "${INPUT_DRY_RUN:-}" = "true" ]; then
  DRY_RUN="true"
fi

FORCE="false"
if [ "$EVENT" = "workflow_dispatch" ] && [ "${INPUT_FORCE:-}" = "true" ]; then
  FORCE="true"
fi

if [ "$DRY_RUN" != "true" ] && [ -z "${GH_TOKEN:-}" ]; then
  echo "::error::缺少 PUBLISH_TOKEN secret（fine-grained PAT，contents: write）"
  exit 1
fi

published=0
failed=()
rows=()

# 集市按资产名 package.zip 找包，所以上传前要改名。
# 用临时目录而不是仓库根：本地跑一遍就会在仓库里留一个 700KB 的垃圾文件，
# `git add -A` 很容易把它带进提交。
asset_dir=$(mktemp -d)
trap 'rm -rf "$asset_dir"' EXIT

# release 正文里的「源码仓」：CI 用 GITHUB_REPOSITORY，本地从 origin 推。
source_repo="${GITHUB_REPOSITORY:-}"
if [ -z "$source_repo" ]; then
  source_repo=$(git remote get-url origin 2>/dev/null | sed -e 's#^[^@]*@[^:]*:##' -e 's#^https\?://[^/]*/##' -e 's#\.git$##')
fi

# 汇总表的一行：类型 | 包名 | 前一个版本 | 当前发布版本 | Release
# 参数是 Release 单元格；其余取循环里的当前包。
add_row() {
  rows+=("| ${kind} | ${name} | ${previous} | ${version} | $1 |")
}

release_url() {
  echo "https://github.com/${target}/releases/tag/v${version}"
}

# 用数组而不是 while read：构建工具偶尔读 stdin，会把还没读的清单吞掉（漏包很难发现）
mapfile -t LINES <<< "${PACKAGES:-}"

for line in "${LINES[@]}"; do
  IFS=$'\t' read -r dir name version target kind previous base deps <<< "$line"
  if [ -z "${dir:-}" ]; then
    continue
  fi
  # 新包在基准里没有清单，检测阶段给的是空字符串
  if [ -z "${previous}" ]; then
    previous="—（新包）"
  fi
  echo "::group::${name} ${version} → ${target}"

  if ! pnpm --dir "$dir" build; then
    echo "::error::${name} 构建失败"
    failed+=("${name}: 构建失败")
    add_row "❌ 构建失败"
    echo "::endgroup::"
    continue
  fi

  zip="dist/${name}.zip"
  if [ ! -f "$zip" ]; then
    echo "::error::没有产出 $zip"
    failed+=("${name}: 没有产出 zip")
    add_row "❌ 没有产出 zip"
    echo "::endgroup::"
    continue
  fi

  # 集市要求清单在 zip 根目录（不能多一层包装目录）。
  # 用 case 匹配而不是 `grep -m1`：grep 命中后提前退出会让上游吃 SIGPIPE，
  # 在 pipefail 下整条管道会被判成失败（同一类坑见下面的 assets 检查）。
  entries=$(unzip -Z1 "$zip")
  artifact=""
  while IFS= read -r entry; do
    case "$entry" in
      plugin.json | theme.json | widget.json)
        artifact="$entry"
        break
        ;;
    esac
  done <<< "$entries"
  if [ -z "$artifact" ]; then
    echo "::error::zip 根目录缺少清单文件"
    printf '%s\n' "$entries"
    failed+=("${name}: zip 根目录缺清单")
    add_row "❌ zip 根目录缺清单"
    echo "::endgroup::"
    continue
  fi

  # 检测阶段读的是合成清单，这里核对产物里那一份，防「检测与构建不是同一棵树」
  built_version=$(node -e 'const fs=require("fs");const m=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));process.stdout.write(String(m.version))' "dist/${name}/${artifact}")
  if [ "$built_version" != "$version" ]; then
    echo "::error::产物清单 version 是 ${built_version}，与检测到的 ${version} 不一致"
    failed+=("${name}: 版本不一致")
    add_row "❌ 产物版本是 ${built_version}"
    echo "::endgroup::"
    continue
  fi

  if [ "$DRY_RUN" = "true" ]; then
    echo "dry-run：跳过创建 release（将发布 v${version} 到 ${target}）"
    published=$((published + 1))
    add_row "—（dry-run，未创建）"
    echo "::endgroup::"
    continue
  fi

  tag="v${version}"
  cp "$zip" "$asset_dir/package.zip"

  # 正文自己写，不用 gh 的 --generate-notes：那是按**目标收录仓库**的提交生成的，
  # 而收录仓库早已归档、只剩 README，生成的笔记永远指向一片空白。
  # GitHub 没有「跨仓库生成 notes」的能力，--notes-start-tag 也只能在同一仓库里换起点。
  # 也不写本仓的 `compare/<基准>...<HEAD>`：本仓唯一的「区间」是整仓区间，会把其他包的改动
  # 一起摊开（实测一次发布 159 个文件的 diff，属于该包的只有 7 个），而 GitHub 的 compare
  # 不支持按路径过滤 —— 对单个包的读者来说那是噪音，本包的改动由下面的提交列表给出。
  notes_file="${asset_dir}/notes.md"
  base_sha=""
  head_sha=$(git rev-parse HEAD)
  # 括号里显示短哈希，但要链到本仓的完整提交页 —— 正文里只写裸哈希，读者没法一键看到改动。
  # %h 只用于显示，链接用 %H（缩写长度会随仓库规模变化，不保证唯一）。
  if [ -n "$source_repo" ]; then
    commit_format="- %s ([%h](https://github.com/${source_repo}/commit/%H))"
  else
    commit_format="- %s (%h)"
  fi
  commits=""
  if [ -n "$base" ] && base_sha=$(git rev-parse --verify "${base}^{commit}" 2>/dev/null); then
    # 区间下界是本包上一次发布（不是上一个 release 标签）：标签是仓库级的，一批只发其中几个包
    # `-n 30` 而不是 `| head -30`：head 提前退出会让 git 吃 SIGPIPE，在 pipefail 下整条命令判失败
    #
    # 路径集 = 本包目录 + 它实际用到的仓库内共享目录（第 8 列，由检测阶段从 package.json 的
    # `workspace:*` 依赖算出来）。只按包目录过滤会漏掉真正改变了产物的提交：实测两个 ttf 插件
    # 2.4.2 那版的修复落在 libs/emoji-font，正文只剩一条「版本 +1」；而固定写 `kit libs` 又会让
    # 改 libs/vconsole 出现在每个插件的正文里。
    # `:(exclude)` 剔掉「只改清单版本号」的提交 —— 发布流程必然产生这么一条，对读者等于没说。
    # git 的路径过滤是「提交里任一匹配路径有改动就保留」，所以同时改了 src 与清单的提交仍在。
    paths=("$dir")
    if [ -n "${deps:-}" ]; then
      read -ra shared <<< "$deps"
      paths+=("${shared[@]}")
    fi
    commits=$(git log -n 30 --no-merges --pretty="$commit_format" "${base_sha}..${head_sha}" -- "${paths[@]}" ':(exclude)**/manifest.json')
    if [ -z "$commits" ]; then
      # 区间里只有版本号类提交时退回不过滤的写法，正文不至于是空的
      commits=$(git log -n 30 --no-merges --pretty="$commit_format" "${base_sha}..${head_sha}" -- "${paths[@]}")
    fi
  fi
  note_body=""
  if [ -n "${commits:-}" ]; then
    note_body+=$(printf '## 更新内容\n\n%s' "$commits")
  fi
  # 本包自己的提交历史：`/commits/<ref>/<path>` 是 GitHub 唯一能按路径过滤的入口
  # （compare 不能过滤，整仓区间会把同时发布的其他包一起摊开，见上面的注释）。
  # 两个实测偏差：① `?since=` 只收到「天」，同一组参数下同一天连发同一个包时，上一次发布的
  # 提交会重复出现；② 页面总会带上 ref 那个提交本身，即使它没改这个目录。
  # 都比整仓 diff 好，且不会误导到别的包。
  if [ -n "$source_repo" ] && [ -n "$base_sha" ]; then
    since=$(git log -1 --format=%cs "$base_sha")
    note_body+="${note_body:+$'\n\n'}提交历史：https://github.com/${source_repo}/commits/${head_sha}/${dir}?since=${since}"
  fi
  # 链接指向源码仓：收录仓库里没有这些提交，指过去只会得到一片空白
  if [ -n "$source_repo" ]; then
    note_body+="${note_body:+$'\n\n'}源码：https://github.com/${source_repo}/tree/${head_sha}/${dir}"
  fi
  printf '%s\n' "$note_body" > "$notes_file"

  if gh release view "$tag" --repo "$target" > /dev/null 2>&1; then
    # 集市要求 version 单调递增；同版本覆盖会让已安装用户收不到更新
    if [ "$FORCE" != "true" ]; then
      echo "::error::${target} 已存在 ${tag}，请先抬清单 version 再发（或手动指定 force）"
      failed+=("${name}: ${tag} 已存在")
      add_row "❌ ${tag} 已存在"
      echo "::endgroup::"
      continue
    fi
    echo "${target} 已有 ${tag}，force 覆盖资产"
    if ! gh release upload "$tag" "$asset_dir/package.zip" --repo "$target" --clobber; then
      echo "::error::${name} 覆盖资产失败"
      failed+=("${name}: 覆盖资产失败")
      add_row "❌ 覆盖资产失败"
      echo "::endgroup::"
      continue
    fi
    # 资产覆盖了，正文也要一起换掉，否则重发后还挂着上一次的改动列表
    gh release edit "$tag" --repo "$target" --notes-file "$notes_file" > /dev/null \
      || echo "::warning::${name} 的 release 正文更新失败（资产已替换）"
  elif ! gh release create "$tag" "$asset_dir/package.zip" --repo "$target" --title "$tag" --notes-file "$notes_file"; then
    # 注意：不要加 --prerelease，集市只读 /releases/latest
    echo "::error::${name} 创建 release 失败"
    failed+=("${name}: 创建 release 失败")
    add_row "❌ 创建 release 失败"
    echo "::endgroup::"
    continue
  fi

  # 集市按资产名找 package.zip，名字错了等于没发。
  # 先落到变量再 grep：`gh ... | grep -qx` 的提前退出会让 gh 吃 SIGPIPE，
  # 在 pipefail 下整条管道会被判成失败。
  assets=$(gh release view "$tag" --repo "$target" --json assets --jq '.assets[].name')
  if ! grep -qx 'package.zip' <<< "$assets"; then
    echo "::error::${target} 的 ${tag} 里没有 package.zip 资产"
    failed+=("${name}: 缺 package.zip 资产")
    add_row "❌ 缺 package.zip 资产"
    echo "::endgroup::"
    continue
  fi

  echo "已发布 ${target}@${tag}"
  echo "release: $(release_url)"
  published=$((published + 1))
  add_row "[${tag}]($(release_url))"
  echo "::endgroup::"
done

# ── 汇总表 ───────────────────────────────────────────────────────────────────
# Release 链接只有发布后才知道，所以表格只能在这里生成，不能放在检测步骤。
# 前面空一行：summary 上半部分是检测阶段写的「基准 / 跳过」，紧贴表格会让
# Markdown 把表格当成段落延续。
summary=$'\n| 类型 | 包名 | 前一个版本 | 当前发布版本 | Release |\n| --- | --- | --- | --- | --- |'
for row in "${rows[@]}"; do
  summary+=$'\n'"$row"
done

echo "成功 ${published} 个，失败 ${#failed[@]} 个"
if [ ${#failed[@]} -gt 0 ]; then
  summary+=$'\n\n**失败：**'"${failed[*]}"
fi

# $GITHUB_STEP_SUMMARY 在本地跑时不存在，`set -u` 下直接展开会中止脚本
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  printf '%s\n' "$summary" >> "$GITHUB_STEP_SUMMARY"
fi
# 同一份也打到日志：summary 页面只有打开运行详情才看得到，排查时更需要日志里有
printf '%s\n' "$summary"

if [ ${#failed[@]} -gt 0 ]; then
  printf '%s\n' "${failed[@]}"
  exit 1
fi
