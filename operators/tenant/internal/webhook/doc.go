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

// Package webhook serves the validating admission webhooks for Tenants and ServiceBlueprints.
// It adds the I/O (the cached catalog, the subdomain index) around the pure rules in internal/admission.
package webhook

// The webhooks cover the main resources only, never status, and CREATE and UPDATE only, never DELETE.
// An object being deleted never reaches them, so finalizer removal works during a webhook outage.

// +kubebuilder:webhook:path=/validate-tlm-quantaspace-com-v1alpha1-tenant,mutating=false,failurePolicy=fail,sideEffects=None,matchPolicy=Equivalent,timeoutSeconds=5,groups=tlm.quantaspace.com,resources=tenants,verbs=create;update,versions=v1alpha1,name=vtenant.tlm.quantaspace.com,admissionReviewVersions=v1,patch=`{"matchConditions":[{"name":"not-being-deleted","expression":"!has(object.metadata.deletionTimestamp)"}]}`
// +kubebuilder:webhook:path=/validate-tlm-quantaspace-com-v1alpha1-serviceblueprint,mutating=false,failurePolicy=fail,sideEffects=None,matchPolicy=Equivalent,timeoutSeconds=5,groups=tlm.quantaspace.com,resources=serviceblueprints,verbs=create;update,versions=v1alpha1,name=vserviceblueprint.tlm.quantaspace.com,admissionReviewVersions=v1,patch=`{"matchConditions":[{"name":"not-being-deleted","expression":"!has(object.metadata.deletionTimestamp)"}]}`
