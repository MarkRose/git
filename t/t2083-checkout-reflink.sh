#!/bin/sh

test_description='checkout clones clean files from other worktrees

Files that another worktree has clean, with the same blob, are cloned
on filesystems that support it and written elsewhere. Either way the
checkout must match one done without cloning.'

. ./test-lib.sh

GIT_TEST_REFLINK_THRESHOLD=0
export GIT_TEST_REFLINK_THRESHOLD

# GNU cp has --reflink=always; on macOS, cp -c is clonefile(2). Older
# GNU cp takes -c as --preserve=context, so try it only on macOS.
test_lazy_prereq REFLINK '
	printf "%4096s" x >reflink-probe &&
	if test_have_prereq MACOS
	then
		cp -c reflink-probe reflink-probe2
	else
		cp --reflink=always reflink-probe reflink-probe2
	fi 2>/dev/null
'

# Run "git worktree add" for $1 at $2 with trace2 counters in "trace".
traced_add () {
	rm -f trace &&
	GIT_TRACE2_EVENT="$(pwd)/trace" git worktree add -q --detach "$@"
}

# Files cloned by the last traced command; none without REFLINK.
expect_cloned () {
	if test_have_prereq REFLINK
	then
		echo "$1" >expect
	else
		echo 0 >expect
	fi &&
	sed -n -e "s/^{\"event\":\"counter\",.*\"category\":\"checkout\",\"name\":\"reflink\",\"count\":\([0-9]*\)}$/\1/p" \
		<trace | awk "{ n += \$1 } END { print n + 0 }" >actual &&
	test_cmp expect actual
}

# Worktree $1 is clean and matches a checkout of $2 done by writing.
check_same () {
	test_when_finished "rm -rf ref ref-files wt-files && git worktree prune" &&
	git -c checkout.reflink=false worktree add -q --detach ref "$2" &&
	git -C ref ls-files >ref-files &&
	git -C "$1" ls-files >wt-files &&
	test_cmp ref-files wt-files &&
	while read f
	do
		test_cmp_bin "ref/$f" "$1/$f" || return 1
	done <ref-files &&
	git -C "$1" status --porcelain >out &&
	test_must_be_empty out
}

# A donor worktree at $2 whose index is clean and not racy.
make_donor () {
	git worktree add -q --detach "$@" &&
	git -C "$1" ls-files -z | (cd "$1" && xargs -0 test-tool chmtime =-10) &&
	git -C "$1" update-index -q --refresh
}

cleanup () {
	rm -rf donor wt && git worktree prune
}

test_expect_success 'setup' '
	git config checkout.reflinkMinSize 1 &&
	git commit --allow-empty -m empty &&
	git tag empty &&
	test-tool genrandom one 8192 >one.bin &&
	test-tool genrandom two 8192 >two.bin &&
	test_seq 1000 >text.txt &&
	mkdir dir &&
	test-tool genrandom three 8192 >dir/three.bin &&
	git add one.bin two.bin text.txt dir &&
	git commit -m base &&
	git tag base &&

	mkdir moved &&
	git mv one.bin moved/one.bin &&
	git commit -m moved &&
	git tag moved &&

	git checkout -q --detach base &&
	echo "*.txt eol=crlf" >.gitattributes &&
	git add .gitattributes &&
	git commit -m crlf &&
	git tag crlf &&

	git checkout -q --detach base &&
	echo "*.txt filter=cattxt" >.gitattributes &&
	git add .gitattributes &&
	git commit -m filtered &&
	git tag filtered &&
	git config filter.cattxt.smudge cat &&
	git config filter.cattxt.clean cat &&

	git checkout -q --detach empty
'

test_expect_success 'files clean in another worktree are cloned' '
	test_when_finished cleanup &&
	make_donor donor base &&
	traced_add wt base &&
	expect_cloned 4 &&
	check_same wt base
'

test_expect_success 'switching branches in a worktree clones too' '
	test_when_finished cleanup &&
	make_donor donor base &&
	git worktree add -q --detach wt empty &&
	rm -f trace &&
	GIT_TRACE2_EVENT="$(pwd)/trace" git -C wt checkout -q --detach base &&
	expect_cloned 4 &&
	check_same wt base
'

test_expect_success 'checkout.reflink=false writes every file' '
	test_when_finished cleanup &&
	make_donor donor base &&
	rm -f trace &&
	GIT_TRACE2_EVENT="$(pwd)/trace" \
		git -c checkout.reflink=false worktree add -q --detach wt base &&
	expect_cloned 0 &&
	check_same wt base
'

test_expect_success 'a modified file in the donor is not cloned' '
	test_when_finished cleanup &&
	make_donor donor base &&
	echo change >>donor/one.bin &&
	traced_add wt base &&
	expect_cloned 3 &&
	check_same wt base
'

test_expect_success 'a racily clean donor file is not cloned' '
	test_when_finished cleanup &&
	make_donor donor base &&
	test-tool chmtime =+60 donor/one.bin &&
	git -C donor update-index -q --refresh &&
	traced_add wt base &&
	expect_cloned 3 &&
	check_same wt base
'

test_expect_success 'a moved file is cloned from its old path' '
	test_when_finished cleanup &&
	make_donor donor base &&
	traced_add wt moved &&
	expect_cloned 4 &&
	check_same wt moved
'

test_expect_success 'a donor with other .gitattributes is not used' '
	test_when_finished cleanup &&
	make_donor donor crlf &&
	traced_add wt base &&
	expect_cloned 0 &&
	check_same wt base
'

test_expect_success 'a donor written with core.autocrlf keeps its text files' '
	test_when_finished cleanup &&
	git -c core.autocrlf=true worktree add -q --detach donor base &&
	git -C donor ls-files -z | (cd donor && xargs -0 test-tool chmtime =-10) &&
	git -C donor -c core.autocrlf=true update-index -q --refresh &&
	test_line_count = 1000 donor/text.txt &&
	! cmp text.txt donor/text.txt 2>/dev/null &&
	git -C donor diff-files --quiet &&
	traced_add wt base &&
	expect_cloned 3 &&
	check_same wt base
'

test_expect_success 'files that need a filter are written' '
	test_when_finished cleanup &&
	make_donor donor filtered &&
	rm -f trace &&
	# A higher minimum keeps .gitattributes itself out of the count.
	GIT_TRACE2_EVENT="$(pwd)/trace" \
		git -c checkout.reflinkMinSize=100 worktree add -q --detach wt filtered &&
	expect_cloned 3 &&
	check_same wt filtered
'

test_expect_success 'files below checkout.reflinkMinSize are written' '
	test_when_finished cleanup &&
	make_donor donor base &&
	rm -f trace &&
	GIT_TRACE2_EVENT="$(pwd)/trace" \
		git -c checkout.reflinkMinSize=5000 worktree add -q --detach wt base &&
	expect_cloned 3 &&
	check_same wt base
'

test_expect_success 'files outside the donor sparse checkout are written' '
	test_when_finished cleanup &&
	make_donor donor base &&
	git -C donor sparse-checkout set --no-cone "/*.bin" &&
	test_path_is_missing donor/text.txt &&
	traced_add wt base &&
	expect_cloned 2 &&
	check_same wt base
'

test_expect_success REFLINK 'cloned files share their data' '
	test_when_finished cleanup &&
	make_donor donor base &&
	traced_add wt base &&
	expect_cloned 4 &&
	echo change >>wt/two.bin &&
	test-tool genrandom two 8192 >expect &&
	test_cmp expect donor/two.bin &&
	git -C donor status --porcelain >out &&
	test_must_be_empty out
'

test_done
