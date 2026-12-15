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
	"encoding/json"
	"testing"

	"github.com/go-logr/logr/funcr"
	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"
)

func TestTenantLogConstructor(t *testing.T) {
	g := NewWithT(t)
	var lines []map[string]any
	base := funcr.NewJSON(func(obj string) {
		line := map[string]any{}
		g.Expect(json.Unmarshal([]byte(obj), &line)).To(Succeed())
		lines = append(lines, line)
	}, funcr.Options{})
	construct := tenantLogConstructor(base)

	construct(&reconcile.Request{NamespacedName: types.NamespacedName{Name: "acme"}}).Info("reconciled")
	construct(nil).Info("starting")

	g.Expect(lines).To(HaveLen(2))
	g.Expect(lines[0]).To(And(
		HaveKeyWithValue("tenant", "acme"),
		HaveKeyWithValue("Tenant", map[string]any{"name": "acme"}),
		HaveKeyWithValue("name", "acme"),
		HaveKeyWithValue("namespace", ""),
		HaveKeyWithValue("controller", "tenant"),
		HaveKeyWithValue("controllerGroup", "tlm.quantaspace.com"),
		HaveKeyWithValue("controllerKind", "Tenant"),
	))
	g.Expect(lines[1]).NotTo(HaveKey("tenant"))
	g.Expect(lines[1]).To(HaveKeyWithValue("controller", "tenant"))
}
