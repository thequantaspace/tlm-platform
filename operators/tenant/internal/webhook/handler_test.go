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

package webhook

import (
	"context"
	"net/http"
	"testing"

	admissionv1 "k8s.io/api/admission/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	tlmadmission "github.com/thequantaspace/tlm-platform/operators/tenant/internal/admission"
)

// handlerFixture builds both admission handlers as controller-runtime serves them, over a fake
// cache with the subdomain index and a small catalog, so a request can skip the CRD schema.
func handlerFixture(t *testing.T) (tenantHook, blueprintHook *admission.Webhook) {
	t.Helper()
	s := runtime.NewScheme()
	if err := tlmv1alpha1.AddToScheme(s); err != nil {
		t.Fatal(err)
	}
	widget := &tlmv1alpha1.ServiceBlueprint{}
	widget.Name = nWidget
	widget.Spec.DefaultEnablement = tlmv1alpha1.DefaultEnablementOptIn
	widget.Spec.Eligibility.Plans = []tlmv1alpha1.Plan{tlmv1alpha1.PlanFree}
	widget.Spec.Parameters = map[string]tlmv1alpha1.ParameterSpec{nCount: {Type: tlmv1alpha1.ParameterTypeInteger}}
	holder := &tlmv1alpha1.Tenant{}
	holder.Name, holder.Spec.Subdomain = "holder", "taken"
	reader := fake.NewClientBuilder().WithScheme(s).WithObjects(widget, holder).
		WithIndex(&tlmv1alpha1.Tenant{}, tlmadmission.SubdomainIndex, func(o client.Object) []string {
			return []string{o.(*tlmv1alpha1.Tenant).Spec.Subdomain}
		}).Build()
	return admission.WithValidator[*tlmv1alpha1.Tenant](s, &TenantValidator{Reader: reader}),
		admission.WithValidator[*tlmv1alpha1.ServiceBlueprint](s, &BlueprintValidator{Reader: reader})
}

const (
	tenantHead    = `{"apiVersion":"tlm.quantaspace.com/v1alpha1","kind":"Tenant","metadata":{"name":"acme"}`
	blueprintHead = `{"apiVersion":"tlm.quantaspace.com/v1alpha1","kind":"ServiceBlueprint","metadata":{"name":"gadget"}`
)

// A 500 in an admission response means a handler error or a recovered panic. Whatever the API
// server sends, including objects the CRD schema would have refused, each handler must allow or
// deny with a 4xx status, never fail.
func TestHandlersNeverFail(t *testing.T) {
	tenantHook, blueprintHook := handlerFixture(t)
	type request struct {
		name      string
		op        admissionv1.Operation
		object    string
		oldObject string
		dryRun    bool
		allowed   bool
	}
	tenantCases := []request{
		{name: "no spec", op: admissionv1.Create, object: tenantHead + `}`},
		{name: "null spec", op: admissionv1.Create, object: tenantHead + `,"spec":null}`},
		{name: "null features", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin@example.com"},"features":null}}`, allowed: true},
		{name: "a null feature entry", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin@example.com"},"features":{"widget":null}}}`, allowed: true},
		{name: "an empty feature key", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin@example.com"},"features":{"":{}}}}`},
		{name: "empty parameters", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin@example.com"},"features":{"widget":{"parameters":{}}}}}`, allowed: true},
		{name: "null parameters", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin@example.com"},"features":{"widget":{"parameters":null}}}}`, allowed: true},
		{name: "array parameters", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin@example.com"},"features":{"widget":{"parameters":[1]}}}}`},
		{name: "a huge number", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin@example.com"},"features":{"widget":{"parameters":{"count":1e400}}}}}`},
		{name: "an unknown plan", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"a","plan":"enterprise","admin":{"email":"admin@example.com"},"features":{"widget":{"enabled":true}}}}`},
		{name: "an empty email", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":""}}}`},
		{name: "an email without @", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin"}}}`},
		{name: "an empty subdomain", op: admissionv1.Create, object: tenantHead + `,"spec":{"admin":{"email":"admin@example.com"}}}`, allowed: true},
		{name: "a taken subdomain", op: admissionv1.Create, object: tenantHead + `,"spec":{"subdomain":"taken","admin":{"email":"admin@example.com"}}}`},
		{name: "a dry run", op: admissionv1.Create, dryRun: true, object: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin@example.com"}}}`, allowed: true},
		{name: "an update that changes nothing", op: admissionv1.Update,
			object:    tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin@example.com"}}}`,
			oldObject: tenantHead + `,"spec":{"subdomain":"a","admin":{"email":"admin@example.com"}}}`, allowed: true},
		{name: "an update of a Tenant being deleted, should matchConditions be missing", op: admissionv1.Update,
			object:    `{"apiVersion":"tlm.quantaspace.com/v1alpha1","kind":"Tenant","metadata":{"name":"acme","deletionTimestamp":"2026-01-01T00:00:00Z"},"spec":{"features":{"nope":{}}}}`,
			oldObject: tenantHead + `}`, allowed: true},
		{name: "an update with no old object", op: admissionv1.Update, object: tenantHead + `,"spec":{"subdomain":"a"}}`},
		{name: "a body that isn't JSON", op: admissionv1.Create, object: `{`},
		{name: "DELETE", op: admissionv1.Delete, oldObject: tenantHead + `}`, allowed: true},
		{name: "CONNECT", op: admissionv1.Connect, allowed: true},
	}
	blueprintCases := []request{
		{name: "no spec", op: admissionv1.Create, object: blueprintHead + `}`, allowed: true},
		{name: "an empty reference", op: admissionv1.Create, object: blueprintHead + `,"spec":{"valueMapping":{"":"", "a":"features.", "b":"features..parameters."}}}`},
		{name: "an empty path", op: admissionv1.Create, object: blueprintHead + `,"spec":{"ingress":[{"path":"","pathType":"RegularExpression"},{"path":"","pathType":"Exact"}]}}`, allowed: true},
		{name: "an empty selector", op: admissionv1.Create, object: blueprintHead + `,"spec":{"eligibility":{"tenantSelector":{}}}}`, allowed: true},
		{name: "a null default", op: admissionv1.Create, object: blueprintHead + `,"spec":{"parameters":{"p":{"type":"integer","default":null}}}}`, allowed: true},
		{name: "an unknown parameter type", op: admissionv1.Create, object: blueprintHead + `,"spec":{"parameters":{"p":{"type":"array","default":[1]}}}}`, allowed: true},
		{name: "an update that changes nothing", op: admissionv1.Update, object: blueprintHead + `}`, oldObject: blueprintHead + `}`, allowed: true},
		{name: "DELETE", op: admissionv1.Delete, oldObject: blueprintHead + `}`, allowed: true},
	}
	for _, tc := range []struct {
		hook     *admission.Webhook
		kind     string
		requests []request
	}{{tenantHook, kindTenant, tenantCases}, {blueprintHook, kindBlueprint, blueprintCases}} {
		for _, r := range tc.requests {
			t.Run(tc.kind+"/"+r.name, func(t *testing.T) {
				req := admission.Request{AdmissionRequest: admissionv1.AdmissionRequest{
					UID: "uid", Operation: r.op, Name: nAcme, DryRun: &r.dryRun,
				}}
				req.Object.Raw = []byte(r.object)
				req.OldObject.Raw = []byte(r.oldObject)
				resp := tc.hook.Handle(context.Background(), req)
				code := int32(http.StatusOK)
				if resp.Result != nil && resp.Result.Code != 0 {
					code = resp.Result.Code
				}
				if code >= http.StatusInternalServerError {
					t.Fatalf("status %d: %v", code, resp.Result)
				}
				if resp.Allowed != r.allowed {
					t.Errorf("allowed = %v, want %v (%v)", resp.Allowed, r.allowed, resp.Result)
				}
			})
		}
	}
}
