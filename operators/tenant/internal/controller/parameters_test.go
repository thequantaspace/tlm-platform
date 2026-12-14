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
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

const nMaxConn = "maxConnections"

var _ = Describe("parameter re-check", func() {
	It("reports ParameterInvalid when a blueprint change breaks an admitted parameter, and leaves the child alone", func() {
		tenant := unique("t")
		ns := tenantNamespace(tenant)
		maximum := int64(1000)
		bp := createBlueprint(unique(bpAlpha), func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Spec.Parameters = map[string]tlmv1alpha1.ParameterSpec{
				nMaxConn: {Type: tlmv1alpha1.ParameterTypeInteger, Default: jsonValue(100), Maximum: &maximum},
			}
			bp.Spec.ValueMapping[keyLimit] = "features." + bp.Name + ".parameters.maxConnections"
		})
		t := newTenant(tenant, tlmv1alpha1.PlanFree)
		t.Spec.Features = map[string]tlmv1alpha1.FeatureSpec{bp.Name: feature(true, map[string]any{nMaxConn: 900})}
		createTenant(t)
		namespaceReady(tenant)
		Eventually(func() any {
			u, _ := childOf(widgetGVK, ns, bp.Name)
			v, _, _ := unstructured.NestedFieldNoCopy(u.Object, "spec", keyLimit)
			return v
		}, timeout, interval).Should(Equal(int64(900)))
		rv := waitChild(widgetGVK, ns, bp.Name).GetResourceVersion()

		updateBlueprint(bp.Name, func(b *tlmv1alpha1.ServiceBlueprint) {
			p := b.Spec.Parameters[nMaxConn]
			p.Maximum = new(int64(500))
			b.Spec.Parameters[nMaxConn] = p
			b.Spec.ValueMapping["label"] = "changed"
		})
		c := expectCond(tenant, svcCond(bp.Name), metav1.ConditionFalse, rollup.ReasonParameterInvalid)
		Expect(c.Message).To(Equal("parameters: spec.features[" + bp.Name + "].parameters.maxConnections: Invalid value: 900: must be less than or equal to 500"))
		expectPhase(tenant, tlmv1alpha1.TenantPhaseDegraded)
		Consistently(func() string { return waitChild(widgetGVK, ns, bp.Name).GetResourceVersion() }, time.Second, interval).Should(Equal(rv))

		updateTenant(tenant, func(t *tlmv1alpha1.Tenant) {
			t.Spec.Features[bp.Name] = feature(true, map[string]any{nMaxConn: 400})
		})
		Eventually(func() any {
			u, _ := childOf(widgetGVK, ns, bp.Name)
			v, _, _ := unstructured.NestedFieldNoCopy(u.Object, "spec", keyLimit)
			return v
		}, timeout, interval).Should(Equal(int64(400)))
		Eventually(func() string { return condOf(tenant, svcCond(bp.Name)).Reason }, timeout, interval).
			ShouldNot(Equal(rollup.ReasonParameterInvalid))
	})
})
