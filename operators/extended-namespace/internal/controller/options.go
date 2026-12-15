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
	"fmt"
	"strings"

	"k8s.io/apimachinery/pkg/api/validate/content"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/validation"
)

// Options describe the tenant operator, which the operator grants Secret access and lets reach onboarding hooks.
type Options struct {
	// TenantOperatorSubject is the tenant operator's ServiceAccount, bound in every tenant namespace.
	TenantOperatorSubject types.NamespacedName
	// TenantOperatorSecretsRole is the ClusterRole that binding refers to.
	TenantOperatorSecretsRole string
	// TenantOperatorNamespace and TenantOperatorPodLabel select the tenant operator pods in allow-from-tenant-operator.
	TenantOperatorNamespace string
	TenantOperatorPodLabel  PodLabel
}

// PodLabel is one label key and value.
type PodLabel struct{ Key, Value string }

// Flags holds the raw flag values, before Options parses and validates them.
type Flags struct {
	Subject     string
	SecretsRole string
	Namespace   string
	PodLabel    string
}

// DefaultFlags are the flag defaults; they describe the tenant operator as config/tenant deploys it.
func DefaultFlags() Flags {
	return Flags{
		Subject:     "tlm-system/tlm-tenant-operator",
		SecretsRole: "tlm-tenant-operator-tenant-secrets",
		Namespace:   "tlm-system",
		PodLabel:    "app.kubernetes.io/name=tlm-tenant-operator",
	}
}

// DefaultOptions are the parsed DefaultFlags.
func DefaultOptions() Options {
	opts, err := DefaultFlags().Options()
	if err != nil {
		panic(err)
	}
	return opts
}

// Bind registers the flags on fs, with DefaultFlags as their defaults.
func (f *Flags) Bind(fs *flag.FlagSet) {
	d := DefaultFlags()
	fs.StringVar(&f.Subject, "tenant-operator-subject", d.Subject, "Namespace/name of the tenant operator's ServiceAccount.")
	fs.StringVar(&f.SecretsRole, "tenant-operator-secrets-role", d.SecretsRole, "ClusterRole bound to the tenant operator in every tenant namespace.")
	fs.StringVar(&f.Namespace, "tenant-operator-namespace", d.Namespace, "Namespace the tenant operator runs in.")
	fs.StringVar(&f.PodLabel, "tenant-operator-pod-label", d.PodLabel, "key=value label on the tenant operator's pods.")
}

// Options parses and validates the flag values.
func (f Flags) Options() (Options, error) {
	subject, err := parseSubject(f.Subject)
	if err != nil {
		return Options{}, err
	}
	label, err := parsePodLabel(f.PodLabel)
	if err != nil {
		return Options{}, err
	}
	if errs := content.IsPathSegmentName(f.SecretsRole); f.SecretsRole == "" || len(errs) > 0 {
		return Options{}, fmt.Errorf("--tenant-operator-secrets-role %q is not a valid ClusterRole name", f.SecretsRole)
	}
	if errs := validation.IsDNS1123Label(f.Namespace); len(errs) > 0 {
		return Options{}, fmt.Errorf("--tenant-operator-namespace %q: %s", f.Namespace, strings.Join(errs, "; "))
	}
	return Options{
		TenantOperatorSubject:     subject,
		TenantOperatorSecretsRole: f.SecretsRole,
		TenantOperatorNamespace:   f.Namespace,
		TenantOperatorPodLabel:    label,
	}, nil
}

func parseSubject(s string) (types.NamespacedName, error) {
	ns, name, ok := strings.Cut(s, "/")
	if !ok {
		return types.NamespacedName{}, fmt.Errorf("--tenant-operator-subject %q must be namespace/name", s)
	}
	if errs := validation.IsDNS1123Label(ns); len(errs) > 0 {
		return types.NamespacedName{}, fmt.Errorf("--tenant-operator-subject namespace %q: %s", ns, strings.Join(errs, "; "))
	}
	if errs := validation.IsDNS1123Subdomain(name); len(errs) > 0 {
		return types.NamespacedName{}, fmt.Errorf("--tenant-operator-subject name %q: %s", name, strings.Join(errs, "; "))
	}
	return types.NamespacedName{Namespace: ns, Name: name}, nil
}

func parsePodLabel(s string) (PodLabel, error) {
	key, value, ok := strings.Cut(s, "=")
	if !ok {
		return PodLabel{}, fmt.Errorf("--tenant-operator-pod-label %q must be key=value", s)
	}
	if errs := validation.IsQualifiedName(key); len(errs) > 0 {
		return PodLabel{}, fmt.Errorf("--tenant-operator-pod-label key %q: %s", key, strings.Join(errs, "; "))
	}
	// An empty value would select pods without the label's value, which is never what we mean.
	if errs := validation.IsValidLabelValue(value); value == "" || len(errs) > 0 {
		return PodLabel{}, fmt.Errorf("--tenant-operator-pod-label value %q is not a non-empty label value", value)
	}
	return PodLabel{Key: key, Value: value}, nil
}
