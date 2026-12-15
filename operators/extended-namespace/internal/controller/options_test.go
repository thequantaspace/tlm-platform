/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package controller

import (
	"flag"
	"testing"

	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/types"
)

func TestDefaultOptions(t *testing.T) {
	NewWithT(t).Expect(DefaultOptions()).To(Equal(Options{
		TenantOperatorSubject:     types.NamespacedName{Namespace: wantOperatorNS, Name: wantOperatorName},
		TenantOperatorSecretsRole: wantSecretsRole,
		TenantOperatorNamespace:   wantOperatorNS,
		TenantOperatorPodLabel:    PodLabel{Key: labelAppName, Value: wantOperatorName},
	}))
}

func TestFlagsBindAndParse(t *testing.T) {
	g := NewWithT(t)
	var f Flags
	fs := flag.NewFlagSet("test", flag.ContinueOnError)
	f.Bind(fs)
	g.Expect(fs.Parse([]string{
		"--tenant-operator-subject=ops/other-operator",
		"--tenant-operator-secrets-role=other-secrets",
		"--tenant-operator-namespace=ops",
		"--tenant-operator-pod-label=example.test/role=tenant-operator",
	})).To(Succeed())
	opts, err := f.Options()
	g.Expect(err).NotTo(HaveOccurred())
	g.Expect(opts).To(Equal(Options{
		TenantOperatorSubject:     types.NamespacedName{Namespace: customNS, Name: customSA},
		TenantOperatorSecretsRole: customRole,
		TenantOperatorNamespace:   customNS,
		TenantOperatorPodLabel:    PodLabel{Key: customLabelKey, Value: customLabelValue},
	}))

	var unset Flags
	unset.Bind(flag.NewFlagSet("defaults", flag.ContinueOnError))
	g.Expect(unset).To(Equal(DefaultFlags()))
}

func TestFlagsValidation(t *testing.T) {
	cases := map[string]struct {
		edit    func(*Flags)
		wantErr string
	}{
		"defaults":                  {edit: func(*Flags) {}},
		"subject without slash":     {edit: func(f *Flags) { f.Subject = wantOperatorName }, wantErr: "must be namespace/name"},
		"subject empty namespace":   {edit: func(f *Flags) { f.Subject = "/tlm-tenant-operator" }, wantErr: "subject namespace"},
		"subject empty name":        {edit: func(f *Flags) { f.Subject = "tlm-system/" }, wantErr: "subject name"},
		"subject extra slash":       {edit: func(f *Flags) { f.Subject = "tlm-system/a/b" }, wantErr: "subject name"},
		"subject uppercase":         {edit: func(f *Flags) { f.Subject = "TLM/x" }, wantErr: "subject namespace"},
		"subject dotted name":       {edit: func(f *Flags) { f.Subject = "tlm-system/op.v1" }},
		"pod label without equals":  {edit: func(f *Flags) { f.PodLabel = labelAppName }, wantErr: "must be key=value"},
		"pod label empty key":       {edit: func(f *Flags) { f.PodLabel = "=x" }, wantErr: "pod-label key"},
		"pod label empty value":     {edit: func(f *Flags) { f.PodLabel = "app=" }, wantErr: "pod-label value"},
		"pod label bad value":       {edit: func(f *Flags) { f.PodLabel = "app=a=b" }, wantErr: "pod-label value"},
		"pod label bad key prefix":  {edit: func(f *Flags) { f.PodLabel = "Bad_Prefix/app=x" }, wantErr: "pod-label key"},
		"secrets role empty":        {edit: func(f *Flags) { f.SecretsRole = "" }, wantErr: "secrets-role"},
		"secrets role with slash":   {edit: func(f *Flags) { f.SecretsRole = "a/b" }, wantErr: "secrets-role"},
		"namespace empty":           {edit: func(f *Flags) { f.Namespace = "" }, wantErr: "tenant-operator-namespace"},
		"namespace not a DNS label": {edit: func(f *Flags) { f.Namespace = "tlm.system" }, wantErr: "tenant-operator-namespace"},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			g := NewWithT(t)
			f := DefaultFlags()
			tc.edit(&f)
			_, err := f.Options()
			if tc.wantErr == "" {
				g.Expect(err).NotTo(HaveOccurred())
				return
			}
			g.Expect(err).To(MatchError(ContainSubstring(tc.wantErr)))
		})
	}
}
