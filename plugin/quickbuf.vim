" *QuickBuf* Creates a prompt to allow for quick
"   \ and non-intrusive buffer switching
" Author:      Jaspreet Panesar <jaspreetpanesar>
" Version:     2.0
" Last Change: 2020 Apr 12
" Licence:     This file is placed in the public domain.

if v:version < 700 || &compatible || exists("g:loaded_quickbuf")
    finish
endif
let g:loaded_quickbuf = 1

"--------------------------------------------------
"   *** CONSTANTS ***
"--------------------------------------------------
" selection vals fallback
let s:c_mselvals = '1234abcdef'
let s:c_mselmax = 10

" todo: w/ flag * get results from :find as well
" and show confirmation w/ to open the new buf

"--------------------------------------------------
"   *** CONFIGURATION ***
"--------------------------------------------------
function! s:setup_config_value(varname, default)
    let varname = 'QuickBuf_'.a:varname
    let val = get(g:, varname, a:default)
    exe "let g:".varname." = '".val."'"
endfunction

call s:setup_config_value('switch_windowtoggle', 0)
call s:setup_config_value('switch_multiselect',  0)
call s:setup_config_value('multiselection_keys', s:c_mselvals)
call s:setup_config_value('easycommandname',     'QuickBuffer')
call s:setup_config_value('grepsearch_command',  'rg -li %%SEARCH%%')
call s:setup_config_value('fallback',  0) " todo use keys over index
call s:setup_config_value('resultscoring', 1)
call s:setup_config_value('alias_maps', 0)
call s:setup_config_value('alias_map_to_window', 0)
call s:setup_config_value('debug', 0)

"--------------------------------------------------
"   *** GLOBALS ***
"--------------------------------------------------
let s:aliases = {}
let s:buffercache = []
let s:hasskim = executable('sk')
let s:hasfuzzy = exists('*matchfuzzy')
               \ && has('nvim-0.12')

"--------------------------------------------------
"   *** Expression Engine ***
"--------------------------------------------------
let s:Expression = {}

function! s:Expression.reset() abort
    let self.input = ''
    let self.inputchars = ''
    let self.inputflags = ['', '']
    let self.data_prefill = ''
    let self.data_matches = []
    let self.cachectx_inputchars = ''
    let self.cachectx_selectionmode = ''
endfunction

" needed to setup object properties
call s:Expression.reset()

function! s:Expression._build(expr) abort
    let self.input = a:expr

    if empty(a:expr)
        return
    endif

    " check for quoted expressions first
    " ie. anything inside start/end quotes will not be seen as a flag
    "   eg. ^"^~/home$"? where 1st ^ is a flag, but 2nd is not
    " (this will match on the very last quote in the expression so quotes
    "  chars can be quoted)
    let pos = matchstrpos(a:expr, '"\zs.*\ze"')

    " otherwise use best guess filepath matching as before. this match
    " limits filename character scope to alphanumeric, some filepath
    " chars and standard path characters
    if pos[1] == -1
        let pos = matchstrpos(a:expr, '[a-zA-Z0-9\._\-%\/:~]\+')
    endif

    let self.inputchars = pos[0]
    if pos[1] > -1
        let self.inputflags[0] = pos[1] > 0 ? a:expr[:(pos[1]-1)] : ''
        let self.inputflags[1] = a:expr[pos[2]:]
    else
        " when no characters were found (ie. prompt empty)
        let self.inputflags = [a:expr, '']
    endif

endfunction

function! s:Expression._complete(value) abort
    " need to use [A]rgLead (not Cmd[L]ine) for command-completion to work correctly
    " as L will also include precending command before argument, eg.
    "   :QBLess test     <- A='test' L='QBLess test'
    call self._build(a:value)

    " send character data to completion func
    " and map flags back into results
    call self._match()
    return map(copy(self.data_matches), {_,val -> self.inputflags[0] . val.value . self.inputflags[1]})

endfunction

function! s:Expression._can_use_cache(mode)
    " TODO what happens with empty cached results?
    " check flags too?
    if empty(self.data_matches)
        call s:debug('can_use_cache(): no matches exist')
        return 0
    elseif a:mode != self.cachectx_selectionmode
        call s:debug('can_use_cache(): selection mode is different')
        return 0
    " elseif empty(self.inputchars) != empty(self.cachectx_inputchars)
    "     call s:debug('can_use_cache(): input empty/not', self.inputchars, self.cachectx_inputchars)
    "     return 0
    elseif match(map(copy(self.data_matches), {_,v -> v.value}), self.inputchars) < 0 && self.input != self.cachectx_inputchars
        call s:debug('can_use_cache(): input not matches anything', map(copy(self.data_matches), {_,v -> v.value}), self.input)
        return 0
    endif
    call s:debug('can_use_cache(): true')
    return 1
endfunction

function! s:Expression._match() abort

    " TESTING using shellslash mode to blanket avoid issues with forward
    " slashe pattern matching on windows
    let slashsave = &shellslash
    let &shellslash = 1
    let userinput = s:forwardslash(self.inputchars)

    while 1
        let mode
         \ = self.hasflag_usealiases()    ? s:enum_selectionmode.aliases
         \ : self.hasflag_usearglist()    ? s:enum_selectionmode.arglist
         \ : self.hasflag_usenoname()     ? s:enum_selectionmode.noname
         \ : self.hasflag_searchtext()    ? s:enum_selectionmode.textmatch
         \ : self.hasflag_altmatch()      ? s:enum_selectionmode.filepath
         \ : self.is_number()             ? s:enum_selectionmode.bufnr
         \ : s:hasskim                    ? s:enum_selectionmode.skim
         \ : s:hasfuzzy                   ? s:enum_selectionmode.fuzzy
         \ : g:QuickBuf_fallback

        " TODO should we move the mode check here?
        if mode == self.cachectx_selectionmode && self._can_use_cache(mode)
            call s:debug('using cache', self.data_matches)

            " TODO filter the matches again based on the latest prompt value
            " but doing this we're basically discarding the results, is that
            " what we want to be doing?
            " doing it this way, we wouldn't want this system to be called
            " 'cache', and should be moreso 'can_use_autocomplete' as a method
            " of optimisation rather than a cache
            " ^ in essence, if we have a set of results already, and those
            " results can be deemed to be 'valid', then use them now

            " if previous results exist (and we can use the cache) and the new input
            " is different, then best case we probably are using one of the
            " autocompleted results (either exactly, or partially) so try
            " and filter to remove any of the unecessary entries

            " if the previous search and current search are different (like we
            " may be searching with an autocompleted entry) then filter - but if
            " it's the same as before then leave matches as they are
            if userinput != self.cachectx_inputchars
                " \ && match(map(copy(self.data_matches), {_,v -> v.value}), userinput) >= 0
                call s:debug('filtering previous matches on ' . userinput)
                call filter(self.data_matches, {_,v -> match(v.value, userinput) > -1})
                call s:debug(self.data_matches)
            endif

            if len(self.data_matches) > 0
                break
            endif
            call s:debug('cache / filter completed with no results')

        endif

        call s:debug('generating matches')

        let results = []
        call s:matchfor_func_refs[mode](results, userinput, {
            \ 'includecurrentbuffer': self.hasflag_includecurrentbuffer(),
            \ 'includedeletedbuffer': self.hasflag_bang(),
            \ 'nofuzzy': self.is_quoted(),
            \ })

        call s:debug('selection mode = '.mode, results)

        let self.cachectx_inputchars = userinput
        let self.cachectx_selectionmode = mode
        let self.data_matches = results

        break
    endwhile

    let &shellslash = slashsave

endfunction

function! s:Expression._score(matches) abort
    if g:QuickBuf_resultscoring
        call s:score_resultsorder(a:matches, {})
        call s:score_analogouspath(a:matches, {'case_insensitive':1})
        " call s:score_recency(a:matches)
        return 1
    endif
    return 0
endfunction

function! s:Expression._promptstr() abort
    " TODO use global switches to generate
    return '>> '
endfunction

function! s:Expression.resolve() abort
    call self._match()
    let matches = self.data_matches

    if len(matches) == 0
        throw 'no-matches-found'
    endif

    if self._score(matches)
        call s:debug("before sort", matches)
        " then sort by the scored values (desc)
        call sort(matches, {a,b -> b.score-a.score})
        call s:debug("after sort", matches)
    endif

    if self.can_multiselect()
        let selc = self.multiselect(matches)
        if selc is v:null
            throw 'no-match'
        endif
    else
        " otherwise always return the top match
        let selc = matches[0]
    endif

    if selc.bufnr <= 0
        throw 'buffer-not-exists'
    endif
    return selc.bufnr

endfunction

" name filter or scan or fetch?
function! s:Expression.fetch(limit=-1) abort
    call self._match()
    return self.data_matches[:a:limit]
endfunction

function! s:Expression.prompt() abort
    " https://github.com/neovim/neovim/issues/16301
    " the definition needs to be an existing ref rather than a new lambda in
    " this one line as the gb-collector will immediatly destroy it
    let expr = input(self._promptstr(), self.data_prefill, 'customlist,'.get(s:CompleteFuncLambdaWrapper, 'name'))
    let self.data_prefill = ''

    if empty(expr)
        throw 'exit-requested'
    endif

    call self._build(expr)

endfunction

function! s:Expression.set_expr(expr) abort
    call self._build(a:expr)
endfunction

" *** Expression Controls ***
function! s:Expression.can_switchto() abort
    return (g:QuickBuf_switch_windowtoggle ? !g:QuickBuf_switch_windowtoggle : self.hasflag_windowtoggle())
endfunction

function! s:Expression.can_multiselect() abort
    " TODO need to rethink this, we should move the len check out of here?
    return (g:QuickBuf_switch_multiselect && len(self.data_matches) > 1 ? !self.hasflag_multiselect() : self.hasflag_multiselect())
    " switch =    1   0   1   1
    " count  =    2   2   1   2
    " flag   =    1   1   1   0
    " ms?..       0   1   1   1
endfunction

function! s:Expression.is_empty() abort
    return empty(self.inputchars)
endfunction

function! s:Expression.is_number() abort
    return match(self.inputchars, '^\d\+$') > -1
endfunction

" *** Expression Flags ***
function! s:Expression._flagmatch(expr) abort
    return match(self.inputflags[0] . self.inputflags[1], a:expr) > -1
endfunction

function! s:Expression.hasflag_usealiases() abort
    return self._flagmatch('#')
endfunction

function! s:Expression.hasflag_usearglist() abort
    return self._flagmatch('\$')
endfunction

function! s:Expression.hasflag_windowtoggle() abort
    return self._flagmatch('@')
endfunction

function! s:Expression.hasflag_multiselect() abort
    return self._flagmatch('?')
endfunction

function! s:Expression.hasflag_bang() abort
    return self._flagmatch('!')
endfunction

function! s:Expression.hasflag_usenoname() abort
    return self._flagmatch('!!')
endfunction

" request current buffer not be removed from results (this does not cancel
" multiselect ? flag, as its meant to be used in conjunction)
function! s:Expression.hasflag_includecurrentbuffer() abort
    return self._flagmatch('??')
endfunction

" useful for using vim regex buffer selection
function! s:Expression.hasflag_usevimcompletion() abort
    return self._flagmatch('\^')
endfunction

function! s:Expression.hasflag_searchtext() abort
    return self._flagmatch('=')
endfunction

function! s:Expression.hasflag_altmatch() abort
    return self._flagmatch('<>')
endfunction

function! s:Expression.is_quoted() abort
    return self._flagmatch('".*"')
endfunction

"--------------------------------------------------
"   *** Expression Engine : Multiselection ***
"--------------------------------------------------
function! s:Expression.multiselect(matches) abort
    " TODO can this be done better?
    let matches = a:matches[:len(g:QuickBuf_multiselection_keys)-1]

    let items   = map(copy(matches), {_, v -> v.repr })
    let idlist  = map(copy(items),   {i -> g:QuickBuf_multiselection_keys[i]})
    let ctxlist = map(copy(items),   {_-> v:null})

    call s:multiselect_showlist(items, idlist, ctxlist)
    " let selc = getcharstr()
    let selc = nr2char(getchar())

    " match escape
    if match(selc, '') > -1
        throw 'exit-requested'

    elseif match(selc, '') > -1
        " return/enter key will pick the first selection
        let idx = 0

    else
        " then sanitise all non-printable charcters (\p) and whitespace
        " (need to discard whole string when non-printables found, as keys like
        "  backspace <80>kb etc can also contain printables chars)
        let selc = match(selc, '[^[:print:]]\|\s') > -1 ? '' : selc
        if empty(selc)
            throw 'invalid-selection-input'
        endif

        " try match the request
        let idx = match(idlist, selc)
        if idx == -1
            let self.data_prefill = selc
            return v:null
        endif

    endif

    " hides the message display helper (press key to continue) on
    " successful selection
    redraw
    return matches[idx]

endfunction

"--------------------------------------------------
"   *** Multiselect Display ***
"--------------------------------------------------
function! s:multiselect_showlist(rowvals, rowids, rowctxs) abort
    echo "\n"
    let idx = 0
    let idlast = len(a:rowvals)
    while idx < idlast
        " TODO(future) support for neat-list
        " if exists('loaded_neatlist') else use generic
        call s:multiselect_showrow_generic(a:rowvals[idx], a:rowids[idx], a:rowctxs[idx])
        let idx += 1
    endwhile
endfunction

" @param records = bufitem
" @param id = value to show before item
" uses generic str value display so any list of str can be multiselected
function! s:multiselect_showrow_generic(val, id, ctx) abort
    echo '[' . a:id . '] ' . a:val . (empty(a:ctx) ? '' : ' : ' . a:ctx)
endfunction

"--------------------------------------------------
"   *** String Matching Functions ***
"--------------------------------------------------

function! s:new_match_item(val, bufnr, repr, ctx='')
    return { 'value':a:val, 'bufnr':a:bufnr, 'repr':a:repr, 'ctx':a:ctx, 'score':0 }
endfu

function! s:matchfor_filepath(results, value, opts={}) abort
    " TODO implement string match algo
    " - try case sensitive match first, then case insensitive
    " - multiple words (sep by space) for increasing accuracy of match

    " this algorithm will work on bufitems, but needs to return
    " raw full/relataive path matches

    " - every buffer will be given a score based on the matching technique
    " - in the end, the results will be collated by
    "     - retrieve highest score in results
    "     - filter and keep results that are equal to hightest score

    " using normal vim completion while match algo is wip
    let matches = getcompletion(a:value, 'buffer')
    if !(a:opts->get('includecurrentbuffer', 0))
        let mybufnr = bufnr()
        call filter(matches, {_,val -> bufnr(val) != mybufnr})
    endif

    for m in matches
        call add(a:results, s:new_match_item(m, bufnr(m), m) )
    endfor

endfunction

function! s:matchfor_aliases(results, value, opts={}) abort
    let mybufnr = bufnr()
    let icb = a:opts->get('includecurrentbuffer', 0)
    for m in filter(keys(s:aliases), {_,val -> val =~? a:value && (icb || s:aliases[val] != mybufnr)})
        call add(a:results, s:new_match_item(m, s:aliases[m], m) )
    endfor
endfunction

function! s:matchfor_arglist(results, value, opts={}) abort
    let aglist = copy(argv())
    for m in filter(aglist, {_,arg -> match(arg, a:value) > -1})
        call add(a:results, s:new_match_item(m, bufnr(m), m) )
    endfor
endfunction

function! s:matchfor_buffernumber(results, value, opts={}) abort
    let FuncRef = a:opts->get('includedeletedbuffer', 0) ? function('bufexists') : function('buflisted')
    if FuncRef(str2nr(a:value))
        call add(a:results, s:new_match_item(a:value, a:value, a:value))
    endif
endfunction

function! s:matchfor_nonamebufs(results, value, opts={}) abort
    " retrieve all noname buffers
    let nonamebufs = getbufinfo({'buflisted':1})

    " remove current buffer from list
    let mybufnr = a:opts->get('includecurrentbuffer', 0) ? v:null : bufnr()
    call filter(nonamebufs, {_,val -> empty(val.name) && val.bufnr != mybufnr})

    if !empty(a:value)
        " TODO this is disabled for the moment (not sure if i want it)
        if 0 && s:isnumber(a:value) && match(map(copy(nonamebufs), {_,v -> v.bufnr}), a:value) > -1
            " filter to specific buffer by bufnr
            call filter(nonamebufs, {_,v -> v.bufnr == a:value})
        else
            " filter to buffers that cantain the provided string
            " TODO configrable option for how many lines to check
            call filter(nonamebufs, {_,val -> match( s:filtered_getbufline(val.bufnr, 50), a:value ) > -1})
        endif
    endif

    for b in nonamebufs
        let bufnr = b.bufnr
        call add(a:results, s:new_match_item(bufnr, bufnr, '[No Name #'.bufnr.']'))
    endfor

endfunction

function! s:matchfor_textinbufs(results, value, opts={}) abort
    let basecmd = g:QuickBuf_grepsearch_command
    let excmd = split(basecmd)->get(0)
    if !executable(excmd)
        call s:show_error(excmd . ' executable cannot be found')
        throw 'terminate'
    endif

    if empty(a:value)
        return
    endif

    let mybufnr = a:opts->get('includecurrentbuffer', 0) ? v:null : bufnr()
    let bufs = getbufinfo({'buflisted':1})
    call map(filter(bufs, {_,val -> !empty(val.name) && val.bufnr != mybufnr}), {_,val -> val.name})

    if !len(bufs)
        return
    endif

    let cmd = substitute(basecmd, '%%SEARCH%%', a:value, '')
    let matches = s:systemcall(cmd, bufs)
    call s:debug(cmd, 'grep-matches='.string(matches), 'grep-buflist='.string(bufs))

    for m in matches
        call add(a:results, s:new_match_item(m, bufnr(m), m))
    endfor

endfunction


function! s:matchfor_skimbuffers(results, value, opts={}) abort
    let mybufnr = a:opts->get('includecurrentbuffer', 0) ? v:null : bufnr()
    let allbufs = getbufinfo({'buflisted':1})
    call map(filter(allbufs, {_,val -> !empty(val.name) && val.bufnr != mybufnr}), {_,val -> val.name})

    if !len(allbufs)
        return
    endif

    " convert to relative paths to current directory (ie. short path)
    let bufs = map(copy(allbufs), {_,val -> fnamemodify(val, ':.')})

    let run = empty(a:value) ? 0 : 2
    for count in range(run)
                " --last-match --reverse
        let cmd = 'sk --algo ari --typos --scheme path --case ignore'..
                \ (a:opts->get('nofuzzy', 0) ? ' --exact ' : '')..
                \ ' --filter "'..escape(a:value, '"$')..'"'
            " need to escape quotes and $ for fish shell
            " todo should we do this in s:systemcall() ?
        let matches = s:systemcall2(cmd, bufs)
        call s:debug(cmd, 'skim-matches='.string(matches), 'skim-buflist='.string(bufs))

        if !empty(matches)
            break
        elseif count == 1
            " if no matches the first time, try again with full path
            let bufs = allbufs
            call s:debug('retrying with full paths')
        else
            return
        endif
    endfor

    for m in (run ? matches : bufs)
        " we want to show the result as the short path
        let short = fnamemodify(m, ':.')
        call add(a:results, s:new_match_item(short, bufnr(m), short))
    endfor

endfunction

function! s:matchfor_fuzzymatch(results, value, opts={}) abort
    " todo: use matchfuzzypos, and then use the returned
    " scores and if the delta between them is very large
    " then only return the first/smallest delta items

    let inc = a:opts->get('includecurrentbuffer', 0)
    let cur = bufnr()

    let mts = getbufinfo(#{buflisted:1})
          \ ->filter({_,x -> !empty(x.name) && (inc || x.bufnr != cur)})
    if !empty(a:value)
        let mts = matchfuzzy(mts, a:value, #{key: 'name'})
    endif

    for bf in mts
        call add(a:results,
        \ s:new_match_item(bf.name, bf.bufnr,
        \   fnamemodify(bf.name, ":~:."))
        \ )
    endfor

endfunction

" fallback idx are here
let s:enum_selectionmode = {
    \ 'filepath' : 0,
    \ 'aliases'  : 1,
    \ 'arglist'  : 2,
    \ 'bufnr'    : 3,
    \ 'noname'   : 4,
    \ 'textmatch': 5,
    \ 'skim'     : 6,
    \ 'fuzzy'    : 7,
    \ }

" order as per enum_selectionmode
let s:matchfor_func_refs = [
    \ function('s:matchfor_filepath'),
    \ function('s:matchfor_aliases'),
    \ function('s:matchfor_arglist'),
    \ function('s:matchfor_buffernumber'),
    \ function('s:matchfor_nonamebufs'),
    \ function('s:matchfor_textinbufs'),
    \ function('s:matchfor_skimbuffers'),
    \ function('s:matchfor_fuzzymatch'),
    \ ]

"--------------------------------------------------
"   *** Match Scoring Functions ***
"--------------------------------------------------

function! s:score_analogouspath(matches, opts={}) abort
    " scores 1 for each path dir that matches the
    " current buffer
    let cpath = expand("%:p")
    if empty(cpath)
        return 0
    endif

    let cis = get(a:opts, 'case_insensitive', 0)
    if cis
        let cpath = tolower(cpath)
    endif
    let slash = &shellslash ? '/' : '\'

    " remove the filename from paths
    let ma = split(cpath, slash, 0)[:-2]
    for mx in a:matches
        let mb = expand('#'.mx.bufnr.':p')
        if cis
            let mb = tolower(mb)
        endif
        let mb = split(mb, slash, 0)[:-2]
        let i = 0
        let length = min([len(ma), len(mb)])
        call s:debug(ma,mb)
        while i<length
            if ma[i] == mb[i]
                let mx.score += 1
                let i += 1
            else
                break
            endif
        endwhile
        call s:debug("score", mx.repr, mx.score)
    endfor
    return 1

endfunction

function! s:score_resultsorder(matches, opts={}) abort
    " TODO delta of scores eq to number of matches
    " low match count = low delta / high match...
    let [a, b, i, l] = [1, 1.1, 0, len(a:matches)]
    while i < l
        " y = a/(i+b)*b
        " y = a/i**b*l
        let a:matches[i].score = float2nr(floor(a/pow(i,b)*l))
        let i += 1
    endwhile
    return 1
endfunction

" possible inspo: recency boost from obsidian ominisearch plugin
function! s:score_recency(matches, opts={}) abort
    let ctime = reltime()
    let recents = {}
    for i in range(len(a:matches))
        let recents[i] = reltimestr(reltime(ctime,
            \ getbufvar(a:matches[i].bufnr, "qb_lastvisited")
            \ ))
    endfor
    " add five to the shortest? time
    let a:matches[
    \ recents->keys()->sort({
    \   k1,k2 -> recents[k1] - recents[k2]
    \ })[0]].score += 5
    return 1
endfunction
" todo: getbufinfo() > lastused

"--------------------------------------------------
"   *** Plugin Interaction ***
"--------------------------------------------------
function! s:pub_prompt() abort
    call s:Expression.reset()

    while 1
        try
            call s:Expression.prompt()
            let bnr = s:Expression.resolve()
            if bnr isnot v:null
                call s:goto_buffer(bnr, s:Expression.can_switchto())
                return
            endif

        catch /exit-requested/
            break
        catch /no-matches-found/
            call s:show_error('could not find any matches')
        catch /buffer-not-exists/
            call s:show_error('selected buffer could not be switched to')
        catch /invalid-selection-input\|no-match\|terminate/
            " do nothing, re-runprompt
        endtry
    endwhile

    redraw

endfunction

" *** Show filtered buffer list only ***
" TODO looks like this has been broken for a whlie?
function! s:pub_list(expr) abort
    " show result based on provided expr
    " ie. same as running prompt with flag ? and without the prompt
    call s:Expression.reset()
    call s:Expression.set_expr(a:expr)
    let matches = s:Expression.fetch()
    let idlist = map(copy(blist), 'v:val.bufnr')
    call s:buffer_list(blist, idlist)
endfunction

" *** Headless Mode ***
function! s:pub_less(expr, noerror=0) abort
    call s:Expression.reset()
    call s:Expression.set_expr(a:expr)
    let err = ''
    try
        let bnr = s:Expression.resolve()
        call s:goto_buffer(bnr, s:Expression.can_switchto())
    catch /no-matches-found/
        let err = 'could not find any matches'
    catch /no-match/
        let err = 'invalid selection'
    catch /exit-requested/
    endtry
    if !a:noerror && !empty(err)
        call s:show_error(err)
    endif
endfunction

"--------------------------------------------------
"   *** Aliases ***
"--------------------------------------------------
function! s:alias_add(name, bufnr, silent=0) abort
    let name = substitute(a:name, '\v^\s*|\s*$', '', 'g')
    if !len(name)
        call s:show_error('no alias name provided')
    elseif match(name, '[^a-zA-Z0-9]') > -1
        call s:show_error('alias name invalid - must be alphanumeric characters only')
    else
        let s:aliases[name] = a:bufnr
        call s:alias_serialise()
        call s:alias_map(name)
        if !a:silent
            echo "alias added '" . name . "'"
        endif
    endif
endfunction

function! s:alias_remove(name) abort
    if s:aliases->has_key(a:name)
        call remove(s:aliases, a:name)
        call s:alias_serialise()
        try
            exe 'unmap <leader>'..a:name
        catch /E31/ | endtry
        echo "alias removed '" . a:name . "'"
    else
        call s:show_error('alias "' . a:name . '" does not exist')
    endif
endfunction


" TODO store buffer filepaths instead (on searlise/desearlise only, and
" rebuild on session load to buff numbers, removing any aliases that were not
" real files, ie. have no matches anymore)
"   ^ or only serialise real file buffers
" This way aliases can be stored in sessions

" TODO call this on BufDelete
function! s:alias_serialise() abort
    let data = []
    for key in keys(s:aliases)
        let val = s:aliases[key]
        let path = expand('#'.val.':p')
        if !empty(path)
            call add(data, key.'#'.path)
        endif
    endfor
    let g:QuickBufAliases = join(data, ',')
endfunction

" TODO call this on SessionLoadPost
function! s:alias_deserialise() abort
    let s:aliases = {}
    for value in split(get(g:, 'QuickBufAliases', ""), ',')
        let data = split(value, '#')
        let bufnr = bufnr(data[1])
        if !empty(bufnr)
            let s:aliases[data[0]] = bufnr
            call s:alias_map(data[0])
        endif
    endfor
endfunction

function! s:alias_map(...) abort
    for name in a:000
        if name =~ '[1-9]'
            exe 'nnoremap <silent> <leader>'..name
            \   ..' '
            \   ..'<cmd>QuickBuffer! #'..name
            \   ..(g:QuickBuf_alias_map_to_window ? '@' : '')
            \   ..'<cr>'
        endif
    endfor
endfu

"--------------------------------------------------
"   *** Helpers ***
"--------------------------------------------------
function! s:goto_buffer(bnr, switchifopen=0) abort
    if a:switchifopen
        let saved = &switchbuf
        let &switchbuf = 'useopen,usetab'
    endif

    try
        exec (a:switchifopen && !empty(win_findbuf(a:bnr)) ? 's' : '') . 'buffer ' . a:bnr
    catch /E86/
        call s:show_error('could not open buffer ' . a:bnr)

    finally
        if exists('saved')
            let &switchbuf = saved
        endif
    endtry

endfunction

" (workaround) wrappers for assigning completion to prompt as dict
" function cannot be referenced (not sure if possible)
function! s:CompleteFuncWrapper(value, ...)
    " TODO think about workfow - where should we be loading the buffercache,
    " and resetting the expression
    "   - we need expression reset to tab complete
    "   - we also need buffer cache to tab complete ?
    call s:Expression.reset()
    return s:Expression._complete(a:value)
endfunction

let s:CompleteFuncLambdaWrapper = {a, ... -> s:CompleteFuncWrapper(a)}

function! s:complete_aliases(A, ...)
    let res = []
    call s:matchfor_aliases(res, a:A)
    return map(res, {_,v -> v.value})
endfunction

function! s:complete_none(...)
    return []
endfunction

function! s:show_error(msg)
    echohl Error
    echo "\n".a:msg
    echohl None
endfunction

function! s:forwardslash(path)
    return substitute(a:path, '\', '/', 'g')
endfunction

function! s:backslash(path)
    return substitute(a:path, '/', '\', 'g')
endfunction

" returns the specified amount of lines starting from the first
" non-blank line
function! s:filtered_getbufline(bufnr, max)
    let lines = getbufline(a:bufnr, 1, '$')
    for i in range(len(lines))
        if !empty(lines[i])
            let lines = lines[i:]
            break
        endif
    endfor
    return lines[:(a:max)]
endfunction

function! s:isnumber(val)
    return match(a:val, '[^[:digit:]]') == -1
endfunction

function! s:systemcall(cmd, items)
    " store buffers to search in a tempfile to solve for issue where
    " a large buffer list causes a command too long error

    " https://vi.stackexchange.com/a/22684
    let tfile = tempname()
    call writefile(a:items, tfile, 'S')
    " TODO or just use 'echo "filename\nfilename"' if
    " result set < 10

    " support win/unix shells
    if &shell =~? 'cmd.exe'
        let prefix = 'type ' . s:backslash(tfile)
    else
        let prefix = 'cat ' . tfile
    endif

    " pipe buffers from tempfile into provided cmd
    let cmd = join([prefix, '|', a:cmd], ' ')
    let matches = systemlist(cmd)

    call s:debug(cmd, tfile, matches)

    " ignoring path style issues
    if len(matches) == 1 && matches[0] == '/usr/bin/bash: /s: No such file or directory'
        call s:show_error('could not resolve paths for environment')
        throw 'terminate'
    endif

    call delete(tfile)
    return matches

endfunction

fu! s:systemcall2(cmd, items) abort
    return systemlist(a:cmd, a:items)
endfu

if g:QuickBuf_debug == 0
    function! s:debug(...)
    endfunction
elseif g:QuickBuf_debug == 1
    function! s:debug(...)
        echo "\n-----DEBUG~PAUSE-----"
        for msg in a:000
            echo string(msg)
        endfor
        echo '---------------------'
        call getchar()
    endfunction
elseif g:QuickBuf_debug == 2
    let s:debuglog = []
    function! s:debug(...)
        for msg in a:000
            call add(s:debuglog, string(msg))
        endfor
    endfunction
    command! QBDebugLog for m in s:debuglog<bar>echo m<bar>endfor
endif

"--------------------------------------------------
"   *** Autocmds ***
"--------------------------------------------------
augroup quickbuf | au!
    " au BufEnter * let b:qb_lastvisited = reltime()
    au SessionLoadPost * call s:alias_deserialise()
augroup END

"--------------------------------------------------
"   *** Commands ***
"--------------------------------------------------
command! QBAliasList echo s:aliases
command! -nargs=1 QBAliasAdd call s:alias_add(<q-args>, bufnr())
command! -nargs=1 -complete=customlist,s:complete_aliases QBAliasRemove call s:alias_remove(<q-args>)
command! -nargs=* QBList call s:pub_list(<q-args>)
command! -nargs=+ -complete=customlist,s:CompleteFuncWrapper QBLess call s:pub_less(<q-args>)
command! QBPrompt call s:pub_prompt()

if g:QuickBuf_alias_maps
    " exe 'nnoremap # <cmd>QBPrompt<cr>'..(g:QuickBuf_switch_multiselect ? '' : '?')..'#'
    nnoremap # <cmd>QBPrompt<cr>#

    fu! s:alias_toggle() abort
        let c = bufnr()
        for [a,b] in s:aliases->items()
            if b==c
                if confirm('remove alias "'..a..'"?', "&Yes", 1)
                    redraw
                    call s:alias_remove(a)
                endif
                return
            endif
        endfor
        let res = input('add alias: #')
        redraw
        call s:alias_add(res, c)
    endfu
    nnoremap <leader># <cmd>call <sid>alias_toggle()<cr>

endif

exe 'command! -bang -nargs=* -complete=customlist,s:CompleteFuncWrapper '..
    \ g:QuickBuf_easycommandname..
    \ ' if empty(<q-args>)<bar>call s:pub_prompt()<bar>else<bar>call s:pub_less(<q-args>, <bang>0)<bar>endif'

" testing only
if g:QuickBuf_debug
    ca QBAA QBAliasAdd
    ca QBAR QBAliasRemove
    ca QBAL QBAliasList
    ca QBP QBPrompt
    command! -nargs=+ -complete=customlist,s:CompleteFuncWrapper B call s:pub_less(<q-args>)
    nnoremap <space><space> :Quick<cr>
endif

