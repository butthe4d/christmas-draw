package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"

	"github.com/butthe4d/christmas-draw/internal/locale"
	"github.com/butthe4d/christmas-draw/internal/round"
	"github.com/butthe4d/christmas-draw/internal/sender"
	"github.com/butthe4d/christmas-draw/internal/store"
)

// runImportWishes loads a wish-list preset ("Name: wish, wish, ..." per line,
// FILE or - for stdin) into the people's empty lists. -check only reports.
// It needs the database a server start created and never creates it.
func runImportWishes(o options, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(o.args) != 1 {
		fmt.Fprintln(stderr, locale.T(defaultLang, "cli.usage", nil))
		return 2
	}
	cfg, ok := loadConfig(o.config, stdout)
	if !ok {
		return 1
	}
	lang := langOf(cfg)
	var text []byte
	var err error
	if o.args[0] == "-" {
		text, err = io.ReadAll(stdin)
	} else {
		text, err = os.ReadFile(o.args[0])
	}
	if err != nil {
		fmt.Fprintln(stderr, locale.M("cli.error", "error", err.Error()).In(lang))
		return 1
	}
	entries, probs := round.ParseWishes(string(text))
	if len(probs) > 0 {
		for _, p := range probs {
			fmt.Fprintln(stderr, p.In(lang))
		}
		return 1
	}
	if _, err := os.Stat(o.db); err != nil {
		fmt.Fprintln(stderr, locale.T(lang, "cli.import_no_db", nil))
		return 1
	}
	st, err := store.Open(o.db)
	if err != nil {
		fmt.Fprintln(stderr, locale.M("cli.error", "error", err.Error()).In(lang))
		return 1
	}
	defer st.Close()
	r := round.New(cfg, st, nil, sender.DryRunLog{}, round.Options{})
	res, probs, err := r.ImportWishes(context.Background(), entries, !o.check)
	switch {
	case errors.Is(err, round.ErrNotEditable):
		fmt.Fprintln(stderr, locale.T(lang, "cli.import_not_editable", nil))
		return 1
	case err != nil:
		fmt.Fprintln(stderr, locale.M("cli.error", "error", err.Error()).In(lang))
		return 1
	case len(probs) > 0:
		for _, p := range probs {
			fmt.Fprintln(stderr, p.In(lang))
		}
		return 1
	}
	key := "cli.import_added"
	if o.check {
		key = "cli.import_would_add"
	}
	// Report in file order: added and skipped people interleave.
	added := map[string]round.ImportCount{}
	for _, a := range res.Added {
		added[a.Name] = a
	}
	skipped := map[string]bool{}
	for _, n := range res.Skipped {
		skipped[n] = true
	}
	for _, e := range entries {
		if a, ok := added[e.Name]; ok {
			line := locale.M(key, "name", e.Name, "count", strconv.Itoa(a.Items)).In(lang)
			if a.OwnIdea {
				line += locale.T(lang, "cli.import_plus_own_idea", nil)
			}
			fmt.Fprintln(stdout, line)
		} else if skipped[e.Name] {
			fmt.Fprintln(stdout, locale.M("cli.import_skipped", "name", e.Name).In(lang))
		}
	}
	if o.check {
		fmt.Fprintln(stdout, locale.T(lang, "cli.import_check_only", nil))
	}
	return 0
}
